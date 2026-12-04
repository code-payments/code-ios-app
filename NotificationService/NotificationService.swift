//
//  NotificationService.swift
//  NotificationService
//

import Foundation
import Network
import os
import UIKit
import UserNotifications
import Contacts
import Intents
import FlipcashCore
import FlipcashAPI
import FlipcashStore

/// The receive bill's trace of what a push wrote to the chat store.
nonisolated private let receiveBillLog = os.Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "com.flipcash.app.ios.NotificationService",
    category: "flipcash.notification-service"
)

/// Rewrites contact pushes to use the user's local contact name, and renders
/// "Sent You Cash" pushes as communication notifications carrying the sender's
/// avatar.
///
/// Phone-to-contact resolution happens on-device. The server sends only E.164s
/// and substitution placeholders; the extension queries `CNContactStore`
/// directly with each phone and applies positional substitutions.
final class NotificationService: UNNotificationServiceExtension {

    /// A contact matched from a push's phone number, carrying the data needed to
    /// substitute its name and render its avatar.
    private struct ResolvedContact {
        let name: String
        let nameComponents: PersonNameComponents
        let thumbnailImageData: Data?
        let phone: String
        let contactIdentifier: String
    }

    /// Serializes the notification hand-off across the three threads that race for it: the system
    /// calls `didReceive` on one thread and `serviceExtensionTimeWillExpire` on a *separate* thread,
    /// and the prefetch `Task` resumes on yet another. `contentHandler` must fire exactly once.
    ///
    /// `contentHandler` and the `UNNotificationContent` are non-`Sendable`, system-vended objects that
    /// are *task-isolated* to `didReceive` (a method on this non-`Sendable` class), so the region
    /// checker won't let them cross into a `Task` or a `Mutex`. The thread-agnostic answer is to own
    /// the serialization manually: an `NSLock` guards every field, and `@unchecked Sendable` is the
    /// *accurate* assertion that the lock is the single ordering point. The `Task` captures this
    /// `Sendable` box — never `self`, never a bare content — so correctness doesn't depend on which
    /// thread the system uses for any callback.
    private final class DeliveryBox: @unchecked Sendable {
        private let lock = NSLock()
        private var contentHandler: ((UNNotificationContent) -> Void)?
        private var content: UNNotificationContent?
        private var alternate: UNNotificationContent?
        private var prefetchTask: Task<Void, Never>?

        /// Arms the box with the handler and the content to deliver — the communication-styled copy
        /// when a sender resolved, else the substituted content. `alternate` is the loud copy a
        /// quieted push is promoted to; `nil` when nothing can promote it. Called once, from
        /// `didReceive`, before the prefetch task or the expiry deadline can run.
        func arm(
            handler: @escaping (UNNotificationContent) -> Void,
            content: UNNotificationContent,
            alternate: UNNotificationContent? = nil
        ) {
            lock.withLock {
                contentHandler = handler
                self.content = content
                self.alternate = alternate
            }
        }

        /// Swaps the waiting quiet content for its loud alternate, keeping the body already
        /// substituted into it. A no-op once delivered, or when there is nothing to promote to.
        func promote() {
            lock.withLock {
                guard contentHandler != nil, let alternate,
                      let mutable = alternate.mutableCopy() as? UNMutableNotificationContent
                else { return }
                if let body = content?.body, !body.isEmpty { mutable.body = body }
                content = mutable
                self.alternate = nil
            }
        }

        /// Replaces the body of the content still waiting to be delivered; a no-op once delivered.
        func replaceBody(_ body: String) {
            lock.withLock {
                guard contentHandler != nil, let mutable = content?.mutableCopy() as? UNMutableNotificationContent else { return }
                mutable.body = body
                content = mutable
            }
        }

        func setPrefetchTask(_ task: Task<Void, Never>) {
            lock.withLock { prefetchTask = task }
        }

        /// Cancels the in-flight prefetch, if any. Called from the expiry thread. Best-effort: the
        /// gRPC bridge isn't cancellation-aware, so this stops work *after* the current RPC rather
        /// than aborting it — the extension's budget (process suspension) is the real stop. A cache
        /// write that lands after delivery is harmless; the content extension reads it on the next expand.
        func cancelPrefetch() {
            let task = lock.withLock { prefetchTask }
            task?.cancel()
        }

        /// Delivers the content to the system exactly once. The first caller — prefetch completion or
        /// expiry deadline — wins; the handler is captured and cleared under the lock (so the loser is a
        /// no-op), then invoked *outside* the lock so a slow or re-entrant system callback can't stall
        /// the other thread.
        func deliver() {
            let captured = lock.withLock { () -> ((UNNotificationContent) -> Void, UNNotificationContent)? in
                guard let handler = contentHandler, let content else { return nil }
                contentHandler = nil
                return (handler, content)
            }
            if let (handler, content) = captured {
                handler(content)
            }
        }
    }

    private let delivery = DeliveryBox()

    private let contactStore = CNContactStore()

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        ExtensionReporting.startIfNeeded()
        ExtensionReporting.breadcrumb("didReceive")

        guard let bestAttemptContent = request.content.mutableCopy() as? UNMutableNotificationContent else {
            contentHandler(request.content)
            return
        }

        guard let payload = NotificationPayload.decode(request.content.userInfo) else {
            contentHandler(bestAttemptContent)
            return
        }

        // Phone-number substitutions resolve to a local contact name, or to the
        // number itself (national format) when no contact matches — the sender is
        // never anonymous. User-ID substitutions (and any kind this client doesn't
        // yet recognize) resolve to the server's per-substitution `fallback`, since
        // the extension can't map a user ID to a display name offline. Only the
        // phone kind yields a resolved contact for the communication styling below.
        let titleContacts: [ResolvedContact?] = payload.titleSubstitutions.map { substitution in
            guard case .phoneNumberToContactName(let phone) = substitution.kind else { return nil }
            return resolve(phone)
        }

        bestAttemptContent.title = SubstitutionApplier.apply(
            template: bestAttemptContent.title,
            resolutions: zip(titleContacts, payload.titleSubstitutions).map { contact, substitution in
                displayText(contact: contact, for: substitution)
            }
        )
        bestAttemptContent.body = SubstitutionApplier.apply(
            template: bestAttemptContent.body,
            resolutions: payload.bodySubstitutions.map { substitution in
                displayText(for: substitution)
            }
        )
        bestAttemptContent.threadIdentifier = payload.groupKey

        // Tag chat pushes with the category so the actions registered in the app attach to the
        // notification. Which category is decided by the chat type the payload itself carries, so
        // the tag is set here — before any store read, which may not resolve in time or at all.
        if payload.category == .chat {
            bestAttemptContent.categoryIdentifier = ChatNotificationCategory.id(
                for: NotificationPayload.chatType(request.content.userInfo) ?? .tipDm
            )
        }

        // Non-chat pushes need no prefetch and no communication styling: deliver the substituted
        // content directly. `bestAttemptContent` is transferred into the handler as its last use.
        guard payload.category == .chat, let conversationID = NotificationPayload.chatID(request.content.userInfo) else {
            contentHandler(bestAttemptContent)
            return
        }

        // A muted chat's push is still delivered and still stored — the server sends it deliberately
        // so the client keeps the message and its unread count — but it must not interrupt.
        //
        // This is the quietest the extension can be. `UNNotificationServiceExtension` has no way to
        // drop a notification: whatever it returns is displayed, and returning nothing displays the
        // original content. `.passive` is the system's floor — the notification joins the
        // notification list without lighting the screen or playing a sound. The foreground path in
        // `PushController` can suppress outright; this one cannot, and a muted chat's message will
        // still appear in the list when the phone is next unlocked.
        //
        // Communication styling is skipped with it: it exists to make the banner prominent, which is
        // the opposite of what a muted chat wants.
        let isMuted = NotificationPayload.isMuted(request.content.userInfo)

        // An archived chat is silenced the same way a muted one is (rule 2), then promoted back if
        // the message proves addressed to the viewer (rule 3). Silent is the default because the
        // answer needs the decrypted body, which only exists after the prefetch, and a push that
        // times out first must land on the quiet side. A missing or unreadable archive file reads as
        // not archived.
        let account = OwnerKeyStore.loadOwnerAccount()
        let archiveFile = account.flatMap { ChatArchiveReader.load(owner: $0.keyAccount.ownerPublicKey) }
        let isArchived = archiveFile?.isArchived(conversationID) == true

        func silenced(_ content: UNNotificationContent) -> UNNotificationContent {
            let quiet = content.mutableCopy() as! UNMutableNotificationContent
            quiet.sound = nil
            quiet.interruptionLevel = .passive
            return quiet
        }

        // "Sent You Cash" (CHAT) renders as a communication notification so the sender's avatar — or
        // the system monogram fallback — shows like a chat app. This styled copy (when a sender
        // resolves; otherwise the substituted content) is what's delivered, from both the prefetch
        // completion and the expiry deadline.
        let loudContent: UNNotificationContent =
            titleContacts.compactMap { $0 }.first.map { sender in
                communicationContent(
                    from: bestAttemptContent,
                    sender: sender,
                    conversationIdentifier: payload.groupKey
                )
            } ?? bestAttemptContent.copy() as! UNNotificationContent

        // Muted never promotes; archived-only may.
        let finalContent: UNNotificationContent = (isMuted || isArchived)
            ? silenced(bestAttemptContent)
            : loudContent
        let promotableContent: UNNotificationContent? = (isArchived && !isMuted) ? loudContent : nil

        // Prefetch the recent transcript into the shared cache so the content extension renders from
        // the cache on expand with no resident gRPC connection. The banner is held until the transcript
        // is cached (the prefetch calls `deliver` after the read, before the slower branding round-trip)
        // so the extension stays alive long enough to populate it. The read's calls stop at
        // `prefetchBudget`; serviceExtensionTimeWillExpire delivers it if anything still runs past that.
        //
        // Arm the box, then spawn the prefetch. Spawning runs in `startPrefetch`, which sees only the
        // `Sendable` `delivery` box + the `Sendable` `ConversationID` — never `self` and never a bare
        // `UNNotificationContent`. Keeping the `Task` out of this `self`-isolated method is what lets
        // the region checker prove the closure crosses no isolation boundary with a non-`Sendable`.
        delivery.arm(handler: contentHandler, content: finalContent, alternate: promotableContent)
        Self.startPrefetch(
            into: delivery,
            for: conversationID,
            embedded: NotificationPayload.chatMessage(request.content.userInfo),
            messageID: NotificationPayload.chatMessageID(request.content.userInfo),
            isGroup: NotificationPayload.chatType(request.content.userInfo) == .group,
            pushedSenderName: NotificationPayload.senderName(request.content.userInfo),
            viewerUsername: promotableContent != nil ? archiveFile?.viewerUsername : nil,
            classifyForArchive: promotableContent != nil,
            muted: isMuted
        )
    }

    /// Spawns the transcript prefetch and registers it on `delivery`. `nonisolated static` and taking
    /// only `Sendable` arguments, so the spawned `Task` captures nothing isolated to a `self` — which
    /// is what keeps the region checker satisfied and the hand-off thread-agnostic.
    private nonisolated static func startPrefetch(
        into delivery: DeliveryBox,
        for conversationID: ConversationID,
        embedded: ConversationMessage?,
        messageID: MessageID?,
        isGroup: Bool,
        pushedSenderName: String?,
        viewerUsername: String?,
        classifyForArchive: Bool,
        muted: Bool
    ) {
        let deadline = ContinuousClock.now + prefetchBudget
        let task = Task {
            await RPCDeadline.$current.withValue(deadline) {
                await cachePreview(
                    for: conversationID,
                    embedded: embedded,
                    messageID: messageID,
                    isGroup: isGroup,
                    pushedSenderName: pushedSenderName,
                    viewerUsername: viewerUsername,
                    classifyForArchive: classifyForArchive,
                    muted: muted,
                    replaceBody: { delivery.replaceBody($0) },
                    promote: { delivery.promote() },
                    deliver: { delivery.deliver() }
                )
            }
        }
        delivery.setPrefetchTask(task)
    }

    override func serviceExtensionTimeWillExpire() {
        // Runs on a *different* thread than `didReceive`. Cancel the prefetch and deliver; `deliver`
        // clears the handler under the lock, so if the prefetch already won this is a no-op — the
        // handler fires exactly once whichever thread arrives first.
        delivery.cancelPrefetch()
        delivery.deliver()
    }

    /// The display for a substitution given an already-resolved contact (the
    /// title path resolves contacts up front to also pick the communication
    /// sender). Phone-number kinds show the contact's name, else the number in
    /// national format (e.g. "(747) 217-6923"), else the raw E.164. Any other
    /// kind falls back to the substitution's server-provided `fallback`.
    private func displayText(contact: ResolvedContact?, for substitution: Flipcash_Common_V1_Substitution) -> String {
        guard case .phoneNumberToContactName(let phone) = substitution.kind else {
            return substitution.fallback
        }
        return contact?.name ?? Phone(phone.value)?.national ?? phone.value
    }

    /// The display for a substitution, resolving the contact on demand (body
    /// path). Delegates to the pre-resolved variant once the contact is known.
    private func displayText(for substitution: Flipcash_Common_V1_Substitution) -> String {
        guard case .phoneNumberToContactName(let phone) = substitution.kind else {
            return substitution.fallback
        }
        return displayText(contact: resolve(phone), for: substitution)
    }

    /// Returns the contact matching `phone`, or `nil` if no contact matches, the
    /// contact has no usable name, or Contacts permission is unavailable.
    private func resolve(_ phone: Flipcash_Common_V1_PhoneNumber) -> ResolvedContact? {
        let predicate = CNContact.predicateForContacts(
            matching: CNPhoneNumber(stringValue: phone.value)
        )
        let keys: [CNKeyDescriptor] = [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactThumbnailImageDataKey as CNKeyDescriptor,
        ]
        guard
            let contact = try? contactStore.unifiedContacts(matching: predicate, keysToFetch: keys).first,
            let name = CNContactFormatter.string(from: contact, style: .fullName),
            !name.isEmpty
        else {
            return nil
        }

        var nameComponents = PersonNameComponents()
        nameComponents.givenName = contact.givenName
        nameComponents.familyName = contact.familyName

        return ResolvedContact(
            name: name,
            nameComponents: nameComponents,
            thumbnailImageData: contact.thumbnailImageData,
            phone: phone.value,
            contactIdentifier: contact.identifier
        )
    }

    /// Augments `content` with an `INSendMessageIntent` so the system renders it
    /// as a communication notification showing `sender`'s avatar. Returns the
    /// unmodified content if the intent can't be applied.
    private func communicationContent(
        from content: UNMutableNotificationContent,
        sender: ResolvedContact,
        conversationIdentifier: String
    ) -> UNNotificationContent {
        let handle = INPersonHandle(value: sender.phone, type: .phoneNumber)
        let image = sender.thumbnailImageData.map { INImage(imageData: $0) }
        let person = INPerson(
            personHandle: handle,
            nameComponents: sender.nameComponents,
            displayName: sender.name,
            image: image,
            contactIdentifier: sender.contactIdentifier,
            customIdentifier: nil
        )
        let intent = INSendMessageIntent(
            recipients: nil,
            outgoingMessageType: .outgoingMessageText,
            content: nil,
            speakableGroupName: nil,
            conversationIdentifier: conversationIdentifier,
            serviceName: nil,
            sender: person,
            attachments: nil
        )
        if let image {
            intent.setImage(image, forParameterNamed: \.sender)
        }

        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .incoming
        interaction.donate(completion: nil)

        return (try? content.updating(from: intent)) ?? content
    }

    // MARK: - Transcript prefetch -

    /// Fetches the recent transcript over a transient gRPC connection and writes the rendered preview
    /// to the shared cache, so the content extension renders it on expand without opening its own
    /// connection. Calls `deliver` once the transcript is cached (or the fetch can't proceed) so the
    /// banner isn't gated on the slower branding round-trip. Best-effort: any failure just leaves the
    /// content extension to fetch live.
    ///
    /// An end-to-end-encrypted chat's push arrives with the server's generic body; once the message it
    /// is about decrypts, `replaceBody` swaps in its preview. A group's title is the group, so the
    /// preview leads with the sender's name: the one the push carried, else the shared store's. On any
    /// failure the server's body stays.
    private static func cachePreview(
        for conversationID: ConversationID,
        embedded: ConversationMessage?,
        messageID: MessageID?,
        isGroup: Bool,
        pushedSenderName: String?,
        viewerUsername: String?,
        classifyForArchive: Bool,
        muted: Bool,
        replaceBody: @Sendable (String) -> Void,
        promote: @Sendable () -> Void,
        deliver: @Sendable () -> Void
    ) async {
        guard let account = OwnerKeyStore.loadOwnerAccount() else { return deliver() }
        let owner = account.keyAccount.owner
        var embedded = embedded
        let storedCursor = storedCatchupCursor(for: conversationID, owner: account.keyAccount.ownerPublicKey)
        do {
            let client = try ChatNotificationClient()
            async let deltaRead = fetchDelta(client: client, owner: owner, conversationID: conversationID, after: storedCursor)
            let fetched = try await client.getMessages(
                owner: owner,
                conversationID: conversationID,
                limit: NotificationPreviewCache.previewLimit,
                retryingEmpty: true
            )
            // The pushed message, fetched by id when the push only named it and the preview missed it.
            if embedded == nil, let messageID, !fetched.contains(where: { $0.id == messageID }) {
                embedded = try? await client.getMessage(owner: owner, conversationID: conversationID, messageID: messageID)
            }
            let rawDelta = await deltaRead
            let embeddedCount = embedded == nil ? 0 : 1
            // One open for all three sources, so an encrypted chat fetches its keys once.
            let opened = await client.open(
                fetched + (embedded.map { [$0] } ?? []) + (rawDelta?.messages ?? []),
                in: conversationID,
                owner: owner,
                selfUserID: account.userID
            )
            let messages = Array(opened.prefix(fetched.count))
            if embedded != nil { embedded = opened[fetched.count] }
            let delta = rawDelta.map {
                ChatDeltaPage(messages: Array(opened.dropFirst(fetched.count + embeddedCount)), head: $0.head, isComplete: $0.isComplete)
            }
            let pushedSenderID = (embedded ?? messages.first { $0.id == messageID })?.senderID
            var knownNames = isGroup ? knownMemberNames(owner: account.keyAccount.ownerPublicKey) : [:]
            if isGroup {
                // A private group's cached roster holds only the viewer, so a member met only there
                // is fetched, as the app does when it renders the chat.
                let senders: [ConversationMessage] = messages + (embedded.map { [$0] } ?? [])
                let unnamed: Set<UserID> = Set(senders.compactMap(\.senderID)).filter { userID in
                    let namedByPush = userID == pushedSenderID && pushedSenderName != nil
                    return userID != account.userID && knownNames[userID] == nil && !namedByPush
                }
                for (userID, name) in await fetchMemberNames(unnamed, owner: owner, client: client) {
                    knownNames[userID] = name
                }
            }
            // Names another member: the push's own substitution for its sender, else the shared store.
            let memberName: (UserID) -> String? = { userID in
                guard isGroup, userID != account.userID else { return nil }
                if userID == pushedSenderID, let pushedSenderName { return pushedSenderName }
                return knownNames[userID]
            }
            let senderName: (UserID) -> String? = { senderID in
                guard isGroup, senderID != account.userID else { return nil }
                return pushedSenderName ?? knownNames[senderID]
            }
            if let body = NotificationPayload.decryptedBody(
                of: messageID,
                in: messages + (embedded.map { [$0] } ?? []),
                senderName: senderName
            ) {
                replaceBody(body)
            }
            let display = ExtensionStore.displayCurrency(owner: account.keyAccount.ownerPublicKey)
            // A pushed payment request names only its id: the lookup words the banner and fills the
            // card. Any failure leaves the server's body and the card-less row.
            var requestCards: [PaymentRequestID: ChatPaymentRequestContent.Card] = [:]
            if let pushed = embedded ?? messages.first(where: { $0.id == messageID }),
               case .widget(.paymentRequest(let requestID)) = pushed.content,
               let preview = await client.paymentRequestPreview(
                   id: requestID,
                   in: conversationID,
                   owner: owner,
                   selfUserID: account.userID,
                   senderName: pushed.senderID.flatMap(senderName),
                   copy: display.map(PaymentRequestCopy.init) ?? PaymentRequestCopy(displayCurrency: .usd, rates: [:])
               ) {
                replaceBody(preview.body)
                requestCards[requestID] = preview.card
            }
            if classifyForArchive {
                let pushed = embedded ?? messages.first { $0.id == messageID }
                let signals = Self.archiveSignals(
                    for: pushed,
                    in: conversationID,
                    fetched: messages,
                    account: account,
                    viewerUsername: viewerUsername
                )
                if ChatArchiveRules.decide(
                    .init(archived: true, muted: false, mentionsViewer: signals.mention, repliesToViewer: signals.reply)
                ).notify {
                    promote()
                }
            }
            guard !messages.isEmpty else {
                // The fetch came back empty but the push still carried a message. Write that one
                // rather than nothing.
                await persist(ChatStoreWrite(preview: merge(fetched: [], embedded: embedded), delta: delta), for: conversationID, isGroup: isGroup, account: account)
                return deliver()
            }
            func items(_ branding: [PublicKey: MintBrandingInfo]) -> [ChatItem] {
                ChatItem.preview(
                    from: messages,
                    selfUserID: account.userID,
                    limit: NotificationPreviewCache.previewLimit,
                    mintBranding: branding,
                    authorName: memberName,
                    display: display,
                    paymentRequestCards: requestCards
                )
            }
            // Cache the messages (currency-code fallback) and release the banner before the branding
            // round-trip, then enrich the cache with token names + icons best-effort — the bubble
            // renders fine without branding if it's slow or the extension is suspended first.
            NotificationPreviewCache.write(items([:]), for: conversationID)

            // Before `deliver()`, not after. The banner pays for the write — a few milliseconds plus
            // roughly 100 ms of checkpoint — but after delivery there is nothing keeping the process
            // alive, and being suspended mid-write while holding the App Group store's lock is the
            // case iOS kills with `0xdead10cc`.
            await persist(ChatStoreWrite(preview: merge(fetched: messages, embedded: embedded), delta: delta), for: conversationID, isGroup: isGroup, account: account)
            deliver()
            // After `deliver()`, beside the branding, so neither delays the banner. Best-effort: iOS
            // may end the extension before the photo lands, which leaves nothing in the store. The
            // banner's budget no longer applies, so each call keeps its own timeout.
            let pushed = embedded ?? messages.first { $0.id == messageID }
            await RPCDeadline.$current.withValue(nil) {
                async let photo: Void = prefetchPhoto(
                    of: pushed,
                    in: conversationID,
                    isGroup: isGroup,
                    muted: muted,
                    owner: owner,
                    selfUserID: account.userID,
                    client: client
                )
                let branding = (try? await client.resolveMintBranding(in: messages)) ?? [:]
                if !branding.isEmpty {
                    NotificationPreviewCache.write(items(branding), for: conversationID)
                }
                await photo
            }
        } catch {
            // Best-effort prefetch — a transport failure: the content extension falls back to a live
            // fetch on open. The store write does not fall back, because the embedded message needs
            // no transport: an offline device still lands the message the push carried.
            ExtensionReporting.capture(error, reason: "Notification preview prefetch failed")
            await persist(ChatStoreWrite(preview: merge(fetched: [], embedded: embedded), delta: nil), for: conversationID, isGroup: isGroup, account: account)
            deliver()
        }
    }

    /// Downloads the pushed message's photo into ``BlobCache/chatPhotos``, so the chat draws it with
    /// no URL mint or download when it opens. What it skips is ``ChatPhotoPushPrefetcher``'s call.
    private nonisolated static func prefetchPhoto(
        of message: ConversationMessage?,
        in conversationID: ConversationID,
        isGroup: Bool,
        muted: Bool,
        owner: KeyPair,
        selfUserID: UserID,
        client: ChatNotificationClient
    ) async {
        guard let message, case .media = message.content else { return }
        // The width a chat's transcript lays out at: the screen the app's window fills.
        let (rowWidth, scale) = await MainActor.run { (UIScreen.main.bounds.width, UIScreen.main.scale) }
        let prefetcher = ChatPhotoPushPrefetcher { blobID in
            try await client.blobDownloadLink(blobID: blobID, in: conversationID, owner: owner)
        }
        await prefetcher.prefetch(
            message,
            selfUserID: selfUserID,
            isGroup: isGroup,
            muted: muted,
            network: await currentNetwork(),
            rowWidth: rowWidth,
            scale: scale,
            decrypt: { await client.blobDecrypt(in: conversationID, owner: owner, selfUserID: selfUserID) }
        )
    }

    /// The network the extension is on, from the first path iOS reports for it.
    private nonisolated static func currentNetwork() async -> ChatPhotoPrefetchNetwork {
        let monitor = NWPathMonitor()
        let path = await withCheckedContinuation { (continuation: CheckedContinuation<NWPath, Never>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            monitor.pathUpdateHandler = { path in
                let first = resumed.withLock { done in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: path) }
            }
            monitor.start(queue: DispatchQueue(label: "flipcash.notification.network-path"))
        }
        monitor.cancel()
        return ChatPhotoPrefetchNetwork(connected: path.status == .satisfied, constrained: path.isConstrained, expensive: path.isExpensive)
    }

    /// Display names of every member the shared store knows, empty names dropped. Empty when the
    /// store can't be read (no store yet, busy, schema mismatch), which leaves rows unnamed.
    private nonisolated static func knownMemberNames(owner: PublicKey) -> [UserID: String] {
        var names: [UserID: String] = [:]
        ExtensionStore.perform(owner: owner, units: [.chat, .userProfile]) { database in
            for (userID, member) in try database.knownMembers() where !member.displayName.isEmpty {
                names[userID] = member.displayName
            }
        }
        return names
    }

    /// Display names for `userIDs` from their profiles, merged into the shared store so the next
    /// push from the same member reads them locally. A failed, missing or nameless profile is left out.
    private nonisolated static func fetchMemberNames(
        _ userIDs: Set<UserID>,
        owner: KeyPair,
        client: ChatNotificationClient
    ) async -> [UserID: String] {
        let profiles = await ProfileBatch.fetch(userIDs) { userIDs in
            try await client.fetchProfiles(userIDs: userIDs, owner: owner)
        }.profiles
        guard !profiles.isEmpty else { return [:] }
        ExtensionStore.perform(owner: owner.publicKey, units: [.userProfile]) { database in
            try database.mergeUserProfiles(profiles)
        }
        return profiles.compactMapValues { profile in
            guard let name = profile.displayName, !name.isEmpty else { return nil }
            return name
        }
    }

    /// Mention and reply signals for the pushed message. The reply target's author comes from the
    /// fetched preview first, then the shared store; a miss is `unknown`. The store read can no-op
    /// (no store yet, busy, schema mismatch), and every one of those lands on `unknown`.
    private nonisolated static func archiveSignals(
        for message: ConversationMessage?,
        in conversationID: ConversationID,
        fetched: [ConversationMessage],
        account: UserAccount,
        viewerUsername: String?
    ) -> (mention: ChatArchiveSignal, reply: ChatArchiveSignal) {
        let mention = ChatArchiveClassifier.mentionsViewer(message, viewerUsername: viewerUsername)
        let reply = ChatArchiveClassifier.repliesToViewer(
            message, selfUserID: account.userID,
            authorOf: { target in
                if let hit = fetched.first(where: { $0.id == target }) { return hit.senderID }
                var author: UserID?
                ExtensionStore.perform(owner: account.keyAccount.ownerPublicKey, units: [.chat]) { database in
                    author = try database.message(id: target, conversationID: conversationID)?.senderID
                }
                return author
            }
        )
        return (mention, reply)
    }

    /// The catch-up cursor the app last stored for this chat, or 0 when it has none or the store
    /// can't be read now. A `busy` store means the app is running and will catch up itself.
    private nonisolated static func storedCatchupCursor(for conversationID: ConversationID, owner: PublicKey) -> UInt64 {
        var cursor: UInt64 = 0
        let outcome = ExtensionStore.perform(owner: owner, units: [.chat]) { database in
            cursor = try database.catchupCursor(conversationID: conversationID)
        }
        return outcome == .wrote ? cursor : 0
    }

    /// The delta since the app's stored cursor, capped so the banner isn't held for long; nil when
    /// there is no cursor or the read fails, which leaves the catch-up to the app.
    private nonisolated static func fetchDelta(
        client: ChatNotificationClient,
        owner: KeyPair,
        conversationID: ConversationID,
        after cursor: UInt64
    ) async -> ChatDeltaPage? {
        guard cursor > 0 else { return nil }
        let start = ContinuousClock.now
        do {
            let page = try await client.getDelta(
                owner: owner,
                conversationID: conversationID,
                afterSequence: cursor,
                limit: deltaMessageLimit,
                deadline: deltaDeadline
            )
            // Elapsed time and size, so the cap and deadline can be tuned from production.
            ExtensionReporting.breadcrumb("store delta: \(page.map { "\($0.messages.count) messages, complete \($0.isComplete)" } ?? "deadline") in \(ContinuousClock.now - start)")
            return page
        } catch {
            // resetRequired, denied, or transport: the app's catch-up handles each of these.
            ExtensionReporting.breadcrumb("store delta failed: \(error)")
            return nil
        }
    }

    /// More messages than this are left to the app; the extension holds them all for one write.
    private nonisolated static let deltaMessageLimit = 200
    /// Runs alongside the preview fetch, so it adds to the banner's wait only past that fetch.
    private nonisolated static let deltaDeadline: Duration = .seconds(2)
    /// How long the banner waits on the server, across every call before it is released.
    ///
    /// A call still running at this point fails, and the path that follows (the empty-read retries'
    /// 750 ms, the store write, the delivery) takes about a second more: a banner in about 9 s, well
    /// inside the roughly 30 s iOS gives the extension. Each call's own 15 s timeout still applies.
    private nonisolated static let prefetchBudget: Duration = .seconds(8)

    /// The messages to write, preferring the fetched copy of any message the push also embedded.
    ///
    /// The two sources overlap by exactly one message in the ordinary case — the push embeds what it
    /// is notifying about, and the fetch returns that as its newest. They agree on `eventSequence`,
    /// so writing both would converge anyway; deduplicating by ID keeps the write to one row per
    /// message and keeps the fetched copy, which is the one the server rendered most recently.
    private static func merge(
        fetched: [ConversationMessage],
        embedded: ConversationMessage?
    ) -> [ConversationMessage] {
        guard let embedded else { return fetched }
        guard !fetched.contains(where: { $0.id == embedded.id }) else { return fetched }
        return fetched + [embedded]
    }

    /// Writes the messages this push produced into the shared store, so the app has them on next
    /// launch instead of fetching them after the user opens the chat.
    ///
    /// The side-car cache is still written above and still owns the content extension's expand. This
    /// is a second destination, not a replacement: the two have different readers, different
    /// lifetimes, and the side-car does not need the store's schema to be current.
    ///
    /// The cursor advances only when the delta from the app's stored cursor ran to its end (see
    /// ``ChatStoreWrite``). Then the app's next catch-up starts at the head and fetches nothing it
    /// already has. Otherwise the cursor stays put, since a preview alone or a capped delta can leave
    /// a gap the app must still fetch. Messages merge on `eventSequence`, so writing the same rows
    /// twice, or rows the app already has, changes nothing.
    ///
    /// No conversation row is synthesized. A conversation the app has never seen stays absent from
    /// the feed until sync introduces it; these rows are a warm transcript for a chat the user
    /// already has, not a way to invent one.
    private static func persist(
        _ write: ChatStoreWrite,
        for conversationID: ConversationID,
        isGroup: Bool,
        account: UserAccount
    ) async {
        // Nothing to write: no rows and no cursor to advance. Opening the store to write nothing
        // would still cost a checkpoint.
        guard !write.messages.isEmpty || write.cursor > 0 else { return }

        let owner = account.keyAccount.ownerPublicKey

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resume = OneShot { continuation.resume() }

            // The assertion is the mitigation: it asks the system to hold off suspension while the
            // store is open. `performExpiringActivity` runs the block on its own queue and calls it a
            // second time, on another thread, when the assertion is being revoked — hence `OneShot`,
            // since resuming a continuation twice traps.
            ProcessInfo.processInfo.performExpiringActivity(withReason: "flipcash.notification.store-write") { expired in
                guard !expired else {
                    // Either the write already finished (and resumed), or it is mid-transaction,
                    // where interrupting it is worse than letting it commit. Just unblock the caller.
                    resume.fire()
                    return
                }

                let outcome = ExtensionStore.perform(owner: owner, units: [.chat]) { database in
                    try database.persistMessages(write.messages, cursor: write.cursor, conversationID: conversationID)
                }

                switch outcome {
                case .wrote:
                    ExtensionReporting.breadcrumb("store write: \(outcome)")
                    // The extension has no swift-log bootstrap, so this goes to the unified log
                    // directly. Ids and the chat kind only: never amounts or message text.
                    receiveBillLog.info("Receive bill push stored rows chatID=\(conversationID.description, privacy: .public) chatKind=\(isGroup ? "group" : "dm", privacy: .public) messageIDs=\(write.messages.map { "\($0.id)" }.joined(separator: ","), privacy: .public) cursor=\(write.cursor, privacy: .public)")
                    // A running app never sees this process's writes on its own; the signal is what
                    // tells it to re-read the store.
                    ChatStoreWriteNotification.post()
                case .noStore, .busy:
                    // Both are ordinary. `noStore` is a user who has not finished login on a
                    // build that owns the shared store; `busy` is the app holding the store's locks,
                    // which means the app is running and will fetch this itself.
                    ExtensionReporting.breadcrumb("store write: \(outcome)")
                case .versionMismatch(let unit):
                    // The app brings the unit forward at its next launch. Worth a breadcrumb because a
                    // mismatch that persists means preload is silently off for this user.
                    ExtensionReporting.breadcrumb("store write skipped, unit \(unit.rawValue) unavailable")
                case .failed(let description):
                    ExtensionReporting.capture(
                        StoreWriteError.failed(description),
                        reason: "Notification store write failed"
                    )
                }

                resume.fire()
            }
        }
    }

    private enum StoreWriteError: Error {
        case failed(String)
    }

    /// Runs its closure at most once, whichever thread gets there first.
    private final class OneShot: @unchecked Sendable {
        private let lock = NSLock()
        private var action: (() -> Void)?

        init(_ action: @escaping () -> Void) {
            self.action = action
        }

        func fire() {
            let captured = lock.withLock { () -> (() -> Void)? in
                defer { action = nil }
                return action
            }
            captured?()
        }
    }

}
