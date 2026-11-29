# The Apple viewer

The Swift side of the irisd viewer for iOS and macOS. `docs/research/15-apple-clients.md` is its
design. The rules it applies are those of `iris-client`, which it reaches through the binding
crate `iris-ffi` (`crates/iris-ffi`). Its build steps are subcommands of `iris-tools`, each
behind a `just` recipe of one line.

## What the tree holds

- `.swift-format` — the settings of `swift format` for the hand-written Swift: four spaces and
  100 columns.
- `IrisKit/Package.swift` — the Swift package of the viewer, for iOS 27.0 and macOS 27.0 in
  Swift language mode 6. Its binary target is the XCFramework, and its target `IrisFFI` is the
  generated Swift. A hand-written target treats every warning as an error.
- `IrisKit/Sources/IrisKit/` — the hand-written Swift of the viewer. `Bearer` is the token of
  the API as the app holds it: trimmed, never empty, visible ASCII alone, and printed by
  nothing. `Transport.swift` makes the request that `URLSession` sends from a request of
  `iris-client`: its method, its URL, its wait for progress, and the bearer in `Authorization`.
  Its `Transport` sends the request and hands back the head of the answer with the body it
  holds. It follows no redirect. It reads of a body what the request says, holds a body only
  whole and within its limit, and counts the bytes against the length the answer declares. It
  keeps no cookie and no cache. `KeychainStore.swift` keeps the bearer of each origin in the
  data protection keychain, on macOS as on iOS. The item is a generic password of the service
  `irisd API bearer` whose account is the URL of the origin. It is readable only while the
  device is unlocked, and it is not synchronized.
  `Connection.swift` is the model the views show. It takes the text of an origin and of a
  bearer to the camera list or to one refusal, and sends nothing before the origin is accepted
  and a bearer is at hand. An empty bearer field means the bearer saved for the origin typed.
  `LiveSocket.swift` carries one session of a live feed over `URLSessionWebSocketTask`, with
  the bearer in its handshake. It admits a message up to the limit that the binding gives,
  follows no redirect, and names the end of a session as `iris-client` does.
  `LiveFeed.swift` runs the sessions of one stream of one camera until it is cancelled. After
  each session it asks the reconnect policy of `iris-client`, through the binding, when to
  connect again. It hands each message to its view, and tells the view how a session ended.
  `SampleBuffers.swift` makes what a decoder of the platform takes. One is the format
  description of the configuration that an init segment gives. The other is the sample buffer
  of a sample, over its range of the message with no copy of the bytes. It is shown on
  arrival, or at a running time that a pairing gives.
  `Pairing.swift` places the picture and the sound of one camera on one clock. It hands each
  sample to the sound clock of the binding and says when the sample is shown: on arrival
  until the sound starts, and from then at its place on the clock.
  `PictureSink.swift` draws the picture of one view: a display layer and the receiver of its
  renderer, which takes each sample for immediate display or for a running time.
  `HostTime.swift` reads the host clock, which the running times count on, and runs a render
  synchronizer on it.
  `LivePicture.swift` is the input of a view: the live decoder of the binding and the sink.
  It hands the sink the configuration of an init segment and the sample of each fragment,
  drops what `iris-client` says to drop, and ends the session on a decoder that was lost.
  With a pairing, it asks the pairing when each sample is shown.
  `LiveInput.swift` reads a message through the live decoder for both inputs of a view.
  `SoundSink.swift` plays the sound of one view: an audio renderer and its receiver, under
  the synchronizer of the picture.
  `LiveSound.swift` is the input of the sound of a view: the live decoder, the pairing, and
  the sink. Each sample plays at the running time that the pairing gives.
  `SoundSwitch.swift` is the sound of one view: off at first, and while it is on its feed
  runs and the app holds the audio of the device. `DeviceAudio.swift` is that audio: the
  audio session of an iPhone, and nothing on a Mac.
  `LiveView.swift` is the model of one live view. It runs the feed while the view is started,
  and says what the view shows. That is connecting, live, a frame too large with its pause, a
  refusal of the daemon with its status, a failure with its text, or no feed. Each has the
  caption that a view puts over its picture.
  `LiveTile.swift` is what a view takes for one stream of one camera: that model and the
  layer to host. `Connection` makes one for a listed camera, with its origin and its bearer.
  The tile of the main stream of a camera with sound has the switch of that sound.
  `Connection` makes the playback of a camera too, with the same origin and bearer.
  `LiveGrid.swift` says which live views run: the tiles on screen, up to sixteen, or the one
  focused camera alone. None runs while the scene of the app is in the background or the
  recordings of a camera are open. A
  connection that shows a camera list holds the grid of it, and closes the grid when it
  leaves the list.
  `Recording.swift` fetches the recording of a window: the segments of a stream, the events
  of its camera, and the playlists a player is handed, each checked by the binding, with the
  timeline of the window.
  `PlaylistLoader.swift` answers the playlist requests of a player from the selection of
  the recording that is played, under a scheme of the app. The player fetches the media
  itself.
  `Playback.swift` is the model of the playback of one camera. It fetches the window a person
  picked, hands its selection to the loader of the playlists, and opens it in a player
  behind a protocol. A window asked for while another is fetched takes its place. It reads
  the player every quarter second for the playhead, and seeks where the timeline is
  touched: to an event within five seconds, and otherwise to the time touched.
  `RecordedPlayer.swift` is the player behind that protocol: an `AVPlayer` with the layer its
  picture is drawn in. It asks the loader for the playlists and holds the audio of the
  device while it plays.
  `WindowChoice.swift` is the window a person picks: one of four lengths, an end, and a step
  earlier or later that never passes the present.
  `Handoff.swift` reads a connection that the build tool hands to the app, so that no one
  types an origin or a bearer. It is a file `handoff.json` in the Application Support of the
  app, with the texts `origin` and `bearer`. The app takes it at launch, removes it, and
  connects as with typed values. The bearer rests in that file only until then, and in the
  Keychain after. A phone app takes one when it comes to the front as well.
  `HandoffWatch.swift` watches the directory for the Mac app, which is not told when it comes
  to the front. So a Mac app that is open takes a handoff the moment it arrives.
- `IrisKit/Tests/IrisFFITests/` — tests that call each export of `iris-ffi` through the
  generated Swift, with the texts that the tests of the crate assert in Rust.
- `IrisKit/Tests/LiveBytes/` — four messages of a live feed as the daemon builds them, which
  both test targets read. A test of `iris-ffi` builds the same four and reads the file.
- `IrisKit/Tests/IrisKitTests/` — the tests of the hand-written Swift. `FixtureServer.swift` is
  an HTTP server on the loopback that the tests of the transport send to, and
  `LiveFixture.swift` a WebSocket server there for the tests of the live socket.
- `project.yml` — the XcodeGen description of the app target `Iris`, for iOS 27.0 and macOS
  27.0. `Iris.xcconfig` includes the signing file when it is there and names no team, no
  identifier, and no device.
- `Iris/` — the sources of the app. `IrisApp.swift` holds one connection and connects again at
  launch. `RootView.swift` shows the view of each phase, and the wait on the local network.
  `ConnectView.swift` takes the origin and the bearer and shows a refusal. `CamerasView.swift`
  shows the grid of live tiles or the one focused camera, and says so when the origin is
  plain HTTP. `PictureView.swift` holds a tile and the focused view, each a picture under the
  caption of its state. The focused view of a camera with sound has the button of its sound.
  `PictureLayer.swift` hosts the layer of a picture in a view. `PlaybackView.swift` holds the
  playback of a camera: the picture of the player, the timeline drawn in a canvas, and the
  controls of the window.
  `Info.plist` holds the Local Network description and the transport-security exceptions: the
  private and shared ranges and the loopback that `iris-client` admits for plain HTTP.
  `Iris.entitlements` names the keychain access group of the app.
- `IrisKit/Generated/` — what `just apple-ffi` writes, which git ignores: the XCFramework of the
  binding, `iris_ffiFFI.xcframework`, and the Swift that UniFFI generates for it,
  `IrisFFI/iris_ffi.swift`. Neither is edited by hand.

Git also ignores the Xcode project, the build directories and user data of SwiftPM and Xcode,
and the signing settings, which name a person's team and bundle identifier.

## What the app shows

Once connected, the app shows a grid with one tile for each camera, on its sub stream. A tile
plays while it is on screen, and sixteen play at once at most. A tile that shows no picture
says why: that it connects, that the daemon refused the feed, or that the feed failed.

A tap on a tile focuses its camera. Its main stream plays alone, and a button leads back to
the grid. A camera with sound has a button that turns the sound on and off. The sound is off
at first. Once it plays, the picture is held half a second, so that the two agree.

A button of the focused view opens the recordings of its camera, on the last hour. The main
stream plays with its recorded sound, under a timeline that shows what was recorded and the
events. A touch on the timeline seeks to the time under it, or to an event within five
seconds of it. A menu picks 15 minutes, an hour, six hours, or 24 hours, and two buttons
step the window earlier or later. No live view runs while recordings are open.

On an iPhone the live views stop while the app is in the background, and start again when
it returns. A recording is paused there.

No program checks how a picture looks or how a sound is heard
(`docs/research/15-apple-clients.md` §10). A person checks these by looking and listening.
Live, they are the grid and a focus on each device, the sound of a camera against its
picture, and the pictures after the app returns from the background. Recorded, they are a
recording with its sound, and a touch on its timeline.

## What a refusal says

`Refusal.swift` turns an error into one case for each thing a person can do about it, and
gives each case a message and advice. The text of a refusal of `iris-client` or of the daemon
is shown as it stands.

| Case | Message | Advice |
|---|---|---|
| The text is no origin | the text of `iris-client` | Write the daemon's origin as https://NAME:PORT, or as http://ADDRESS:PORT for an address in a private range. |
| The bearer is no token | The bearer token is empty or holds a character a token cannot. | Paste the daemon's bearer token. |
| The Keychain refused | The Keychain refused the bearer (OSStatus N). | Unlock the device and connect again. |
| No access to the local network | Iris may not reach the local network. | Allow it in Settings > Privacy & Security > Local Network (macOS: System Settings > Privacy & Security > Local Network). |
| Transport security blocked plain HTTP | App Transport Security refused plain HTTP to HOST. | Use an https origin, or an address in a private range. |
| No network | This device is not on a network. | Join the network or start the tunnel the daemon is on, and connect again. |
| The daemon does not answer | The daemon at ORIGIN does not answer. | Check that irisd is running, that the port is right, and that the tunnel is up. |
| A secure connection failed | A secure connection to ORIGIN could not be made. | Check that the daemon serves TLS at this origin, and connect again. |
| The certificate is not trusted | The certificate of ORIGIN is not trusted. | Give the daemon a certificate this device trusts for its name. |
| Something else failed | what failed | Connect again; the message says what failed. |
| The daemon refused the bearer (401) | the text of `iris-client` | Enter the daemon's bearer token again. |
| The daemon refused with another status | the text of `iris-client`, with the message of the daemon | The daemon's message says why it refused. |
| The answer broke a rule | the text of `iris-client` | The daemon's answer broke the API's rules: check that Iris and irisd come from one release. |

A request that fails as not connected is probed before it is called offline, because the
system gives that error for a denial of the local network too. `LocalNetworkProbe.swift` opens
a connection to the daemon and waits as long as the request would have waited for its answer.
A connection that opens means the request runs once more. At the end of the wait, a path that
was denied the local network is that refusal, and any other is no network. A person who turns
access on during the wait is served without asking again: the system tries the connection again.

## Signing

Every build of the app is signed with the team of the builder's Apple Development identity,
for macOS as for iOS. The team and the bundle identifier of the app identify the builder, so
they live in a file beside the tracked settings that git ignores: `Signing.local.xcconfig`.

`just apple-signing` writes that file when it is absent. It reads the team from the Apple
Development certificates in the keychains of the Mac, and it draws a bundle identifier of a
fixed prefix and a random suffix, which names no one. It prints neither. A file that is there
stays as it is.

The recipe stops when the certificates name no team or more than one. The file is then written
by hand, with these three settings:

```
CODE_SIGN_STYLE = Automatic
DEVELOPMENT_TEAM = the ten characters of the team
PRODUCT_BUNDLE_IDENTIFIER = an identifier no other app has
```

## Requirements

- macOS 27 and Xcode 27, for `lipo` and `xcodebuild`.
- XcodeGen, for the Xcode project of the app, and an Apple Development identity in the
  keychain, for its signed builds.
- `just`, and the Rust toolchain that `rust-toolchain.toml` names, with the five Apple targets:

  ```sh
  rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
  rustup target add aarch64-apple-darwin x86_64-apple-darwin
  ```

## Building the binding

`just apple-ffi` builds `iris-ffi` alone as a static library for iOS, the iOS simulator, and
macOS, at the deployment targets iOS 27.0 and macOS 27.0. It merges the two simulator libraries
and the two macOS libraries, generates the Swift from the macOS library with the generator that
`iris-ffi` builds, and assembles the XCFramework. It stops before any build when the graph of
the binding holds a networking, TLS, or C crate.

Run it after any change to `crates/iris-ffi` or to a crate it depends on. The generated Swift
and the library must come from one build: the design records an app built from stale generated
Swift that stopped at its start with "UniFFI API checksum mismatch"
(`docs/research/15-apple-clients.md` §3.5). Once the recipe has run, a build of the Swift needs
no Rust toolchain (§3.5).

## Checking the tree

`just apple-check` packages the binding as `just apple-ffi` does, so the Swift is checked
against the library of the same tree. It then runs `swift format lint --strict` over the
hand-written Swift and `swift test` over the package on macOS. It then writes the Xcode
project and builds the app for macOS, the iOS simulator, and iOS, each signed with the team of
the signing file. It stops at once when that file is absent. It stops too when the tests or a
build print a warning of the compiler: neither command fails on one. Run it after any change
to this tree or to `crates/iris-ffi`: `just check` leaves it out, and CI has no Mac.

The signed macOS app is left at `target/apple-xcode/Build/Products/Release/Iris.app`. To work
in Xcode, run `xcodegen generate --spec apple/project.yml` and open the project it writes
beside that file, `Iris.xcodeproj`, which git ignores.

No test draws a view. The tests of the package cover the model the views draw, and the builds
show that the views compile with warnings as errors.

The tests run on macOS alone. `docs/research/15-apple-clients.md` §3.7 records that
`xcodebuild test` did not start a test process in an iOS simulator.

## Handing the app its daemon

No one types the origin of a daemon or its bearer after a build. Two variables name the
daemon, as they do for the Linux viewer: `IRISD_API` its origin, and `IRISD_TOKEN` its
bearer. The recipes read them from the shell, or from a file `.env` at the root of the tree,
which git ignores and `just` loads:

```sh
IRISD_API='https://nvr.example:8443'
IRISD_TOKEN='the bearer of the daemon'
```

Keep that file readable by its owner alone (`chmod 600 .env`). With both set:

- `just apple-device` hands them to the app on the phone between the install and the launch.
- `just apple-mac` builds the Mac app, hands them to it, and opens it. A Mac app that is open
  takes them the moment they arrive, and keeps running the build it was started from: quit it
  first to run a build made since.

The app saves the bearer in the Keychain for that origin and shows the cameras live. A recipe
prints neither value and puts neither in an argument. With neither variable set, a recipe
hands over nothing and says so, and the form of the app takes typed values. One variable
without the other stops the recipe.

## Checking against a daemon

`just apple-live` fetches the camera list of a running daemon through the Swift transport and
passes it through the check of `iris-client`, in a test process on macOS. It then opens the
live feed of the sub stream of the first camera and reads thirty samples through the live
decoder. It fetches the last ten minutes of that stream as a recording and passes each
answer through its check. The same two variables name the daemon: `IRISD_API` its origin,
and `IRISD_TOKEN` its bearer.

The recipe prints neither value and puts neither in an argument. It stops when either is
missing. The suite it runs, `LiveDaemon`, is skipped in every other run of the tests.

## On an iPhone

`just apple-device` packages the binding, builds the signed app for one iPhone, installs it
there with `devicectl`, hands it the daemon that the two variables above name, and launches
it. The phone is paired with the Mac and has Developer Mode on. It must be unlocked for the
launch: a locked phone takes the install and refuses the launch. A daemon that was handed
over then waits in the container of the app, and the app takes it when it is next opened.

The recipe installs on the one paired physical iPhone that `devicectl` lists. When more than
one is paired, `IRIS_DEVICE` names the phone by its udid, in the environment or as a line
`IRIS_DEVICE = <udid>` of the signing file. The recipe prints no device identifier and no
bundle identifier. The output of `xcodebuild` and `devicectl`, which it passes on, can hold
either.

Without a paid developer membership the provisioning profile of the app lasts seven days
(`docs/research/15-apple-clients.md` §6). `just apple-device` then installs the app again.

When iOS asks whether Iris may find devices on the local network, allow it. The app waits
meanwhile, and goes on once it reaches the daemon.
