# Session iOS threat model

**This enrolment is source-only.** The app needs Xcode and Apple's SDKs, which do not run on Linux,
so the image contains neither a build of the app nor a way to run its tests. Expect findings to rest
on reading the code, and say in each report what could not be run.

## What this project does

Session is an end-to-end encrypted messenger with no phone number or email sign-up. Messages travel
over onion requests and wait in a swarm of service nodes until the recipient's devices collect them.
This is the iPhone and iPad app, written in Swift. Its cryptography, config sync, protocol decoding
and networking come from libsession, a C++ library that the app calls through its C API.

Session's promise to users is that message content, contact lists and account data are readable
only by the user's own devices and the intended recipients, and that the network learns as little
metadata as possible. A bug matters in proportion to how much of that promise it breaks.

## Where untrusted input enters

Treat every byte that arrives from outside the app as attacker-controlled. In particular:

- **Messages from other users**, one-to-one, closed-group and community:
  `SessionMessagingKit/Sending & Receiving/` (`MessageReceiver`, `Message Handling/`, `Pollers/`) and
  `SessionMessagingKit/Jobs/MessageReceiveJob.swift`.
- **Push notifications**, handled in a separate process: `SessionNotificationServiceExtension/`.
- **Config messages** from the user's other devices and from other members of a closed group:
  `SessionMessagingKit/LibSession/` and `SessionMessagingKit/Jobs/ConfigMessageReceiveJob.swift`.
- **Service-node, file server, community server and Pro backend responses**: `SessionNetworkingKit/`,
  `SessionMessagingKit/Open Groups/` and `SessionMessagingKit/SessionPro/`.
- **Attachments and media**: download and decryption
  (`SessionMessagingKit/Jobs/AttachmentDownloadJob.swift`), then type detection and decoding of
  images, GIFs, video and audio (`SessionUtilitiesKit/Media/`), including profile pictures.
- **Link previews**: HTML, metadata and images from a website
  (`SessionMessagingKit/Sending & Receiving/Link Previews/`).
- **Text a user is given by someone else**: message bodies and display names as rendered, links,
  community URLs, QR codes, Session IDs.
- **Other apps on the device**: the share extension (`SessionShareExtension/`) and the URL schemes
  opened through `Session/Meta/AppDelegate.swift`.
- **Calls**: signalling messages and the peer connection (`Session/Calls/`,
  `SessionMessagingKit/Calls/`).

## Adversaries

In scope:

- **Any other Session user**, including strangers who send a message request, members of a group or
  community the victim is in, and call partners.
- **A malicious service node**, including one in the victim's swarm or on an onion path. It can
  drop, delay, replay, reorder and re-date stored messages, and return arbitrary responses, but it
  cannot sign as a user.
- **A malicious community, file or Pro server**, or anything able to answer in its place, and **a
  malicious website** that a link preview is made for.
- **Another app on the same device**, using a URL scheme or the share sheet.
- **A passive network observer.**

Out of scope:

- A fully compromised device: a jailbreak, or an attacker holding the unlocked phone. (Secrets the app
  leaves where they do not belong, such as logs or unprotected files, are in scope.)
- Debug builds and developer settings.

Accepted by design, so not findings on their own:

- Anything the holder of an account's recovery password can do. One-to-one messages are encrypted to
  the account's long-term key, without forward secrecy, so the recovery password decrypts past and
  future messages.
- A community server, and everyone in the community, reading what is posted there. Community messages
  are not end-to-end encrypted. Direct messages sent through a community server are.
- Requests that skip onion routing once the user has turned the feature on, which the app warns about:
  link previews contact the linked site, GIF search contacts Giphy, and voice and video calls show
  the user's IP address to the call partner and to a Session Foundation server. The same request
  happening while the feature is off, or before the user accepts a call, is a finding.
- Apple learning that a device received a notification, when the user chose Fast Mode. The
  notification's content is encrypted.
- Denial of service that the protocol cannot prevent: a swarm withholding all messages, a server
  refusing to answer, flooding with valid traffic.
- `ARCHITECTURE.md` describes one-to-one encryption as a double ratchet with forward secrecy. That is
  not what the app ships; the first item in this list is.

## Components that matter most / least

Most:
- Receiving: parsing, sender and permission checks, and what each message type is allowed to change.
- Calls into libsession's C API, where a wrong length, lifetime or thread turns remote data into
  memory corruption.
- Attachment and media handling, since a contact can send any file.
- The notification and share extensions, which handle outside data in their own processes.
- Storage of keys and the database password in the Keychain, and what the app group container shares.

Least:
- Tests, `Scripts/`, and CI configuration.
- Generated strings and the generated protobuf code itself, as opposed to how its output is used.
- Third-party packages: report a bug there to its own project. It is in scope here only when the
  defect is in how the app uses the package.
- libsession's own code, under `/opt/libsession`. It is enrolled separately as `libsession-1x`. Report
  a defect in it here only when reaching it depends on the app.

## How to exercise it

- `/opt/swift-packages/` holds the source of the app's Swift packages at the revisions it pins.
- `/opt/libsession` holds libsession's source at the version the app pins, built with its tests in
  `/opt/libsession/build`. The app normally links it as a prebuilt binary.
- `/opt/linux-harness/build.sh` builds the app's generated protobuf code on Linux as the Swift package
  `SessionProtos`. It is a base for a small program that feeds bytes to the message parsers.
- Code that needs only Foundation can be copied out and run with the Swift toolchain in the image.
  `swiftc -frontend -parse <file>` checks the syntax of any other file.
- `ARCHITECTURE.md` describes the modules, message pipeline and storage.

## How we rate severity

<!-- PROPOSAL: the scale agreed for libsession, extended with app-level cases. Not yet approved. -->

Rate by what an in-scope adversary achieves, not by bug class alone.

- **Critical**
  - Code execution, or a memory-corruption bug with a credible path to it, reachable remotely
    without user interaction (a received message, config, image, swarm or server response).
  - Disclosure of message plaintext, or of private key material (recovery password, account keys,
    group keys), to a party not entitled to it.
  - Forging a message or config that the victim accepts as authentic from someone else; joining a
    closed group without being admitted.
- **High**
  - Code execution that needs one ordinary action from the user, such as opening a conversation, an
    attachment or a link.
  - Memory-safety bugs (out-of-bounds read or write, use-after-free, double free, uninitialised
    read) reachable from untrusted input, without a demonstrated exploit.
  - Changing closed-group membership or keys without the rights the design requires.
  - Another app reading messages, keys or attachments, or acting as the user without their
    confirmation.
  - Persistent denial of service: input that crashes or wedges the app on every start, or permanently
    breaks a conversation or group.
- **Medium**
  - Transient remote denial of service: a crash, hang or excessive memory or CPU use that a restart
    clears.
  - Metadata disclosure beyond the accepted cases above: who a user talks to, group membership, or an
    IP address leak around onion routing, such as a message that makes the app contact a server of
    the sender's choosing.
  - State a malicious service node can corrupt by replaying or re-dating messages, when the app
    recovers on its own.
  - Misleading the user about who sent something or where a link leads, when the user could still
    notice.
- **Low**
  - Bugs that need an unlocked device in the attacker's hands; leaks of non-secret data to logs;
    hardening gaps with no demonstrated impact.
