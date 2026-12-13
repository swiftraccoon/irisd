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
  At launch it connects with the remembered origin and the bearer saved for it, and a Keychain
  that refuses to give the bearer is shown as a refusal.
  `LiveSocket.swift` carries one session of a live feed over `URLSessionWebSocketTask`, with
  the bearer in its handshake. It admits a message up to the limit that the binding gives,
  follows no redirect, and names the end of a session as `iris-client` does.
  A session in which nothing arrives for the limit of silence of the binding (`liveSilence()`,
  ten seconds) ends as failed. One watchdog of the session sleeps until the wait of the receive
  that is open has lasted the limit, and then ends the session as failed and cancels its task.
  The limit covers the answer to the handshake, the first message, and each next one.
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
  audio session of an iPhone, and nothing on a Mac. The session is active while a sound
  plays or a view keeps it, and mixed with the sound of other apps while nothing plays.
  `LiveView.swift` is the model of one live view. It runs the feed while the view is started,
  and says what the view shows. That is connecting, live, a frame too large with its pause, a
  refusal of the daemon with its status, a failure with its text, or no feed. Each has the
  caption that a view puts over its picture.
  `LiveTile.swift` is what a view takes for one stream of one camera: that model and the
  layer to host. `Connection` makes one for a listed camera, with its origin and its bearer.
  A tile of a camera with sound has the switch of that sound, on either stream.
  `Connection` makes the playback of a camera too, with the same origin and bearer.
  `LiveGrid.swift` says which live views run: the tiles on screen, up to sixteen, the views
  of the one group that is open, or the one focused camera alone. None runs while the scene
  of the app is in the background or the recordings of a camera are open. On an iPhone no
  tile and no view of a group runs under a sheet (`LiveGrid.sheet(covers:)`). On a Mac the
  scene is in the background while the app is not seen (`LiveGrid.Scene`). The sound of a
  camera is one state, and the grid carries it between the tile of the camera, its view in
  a group, and its focus. A connection that shows a camera list holds the grid of it, and
  closes the grid when it leaves the list.
  `Layout.swift` is how the owner of a device arranged the cameras of one daemon: the order
  of the tiles, and the groups. `LayoutStore.swift` keeps it in the defaults of the app for
  each origin, and the grid holds it and keeps each change of it.
  `KeptValues.swift` is what the app keeps between launches by key: the remembered origin
  and the layouts. `UserDefaults` satisfies it, and the app hands the connection its
  standard defaults.
  `Recording.swift` fetches the recording of a window: the segments of a stream, the events
  of its camera, and the playlists a player is handed, each checked by the binding, with the
  timeline of the window. The events are fetched beside the segments and the playlists.
  `PlaylistLoader.swift` answers the playlist requests of a player from the selection of
  the recording that is played, under a scheme of the app. The player fetches the media
  itself.
  `Playback.swift` is the model of the playback of one camera. It fetches the window a person
  picked, hands its selection to the loader of the playlists, and opens it in a player
  behind a protocol. A window asked for while another is fetched takes its place. It reads
  the player every quarter second for the playhead, and seeks where the timeline is
  touched: to an event within five seconds, and otherwise to the time touched. It holds
  the two marks of an export, each set at the place of the player, and what they make by
  the rule of `iris-client`. A window that opens has no mark. It owns the export of the
  camera and starts it over the marked range. Leaving playback stops that export and
  removes its file.
  `Playback.step(_:)` seeks a twelfth of the window later or earlier from the playhead,
  inside the window, for a timeline that accessibility adjusts. A window that opens is read
  at once, so the model says that it plays without a wait for the next reading.
  The model of playback keeps the event at the playhead for thirty days, or releases one
  that is kept, through the loader of `Recording.swift`. It holds the events of the window
  as the daemon answers them. The transport sends the body of that request as JSON.
  `Discovery.swift` is the search for cameras on the network of the daemon: it asks the daemon for a
  probe of three seconds and shows the devices that answer, or the refusal. `AddCamera.swift` is the
  form that adds a camera: what a person types, the lookup that fills the two stream URLs from the
  profiles of the camera, and the request that adds it. The rules of the form are those of
  `iris-client`. The form holds the password of the camera until the daemon has added the camera,
  and nothing prints it. It says when its origin is plain HTTP, over which the password crosses the
  network unencrypted. The connection removes a camera that the API added, and nothing else, and
  lists its cameras again after an add or a removal. The grid of that list keeps the views of
  the cameras that stay, and the views of a camera that left close. A removal lists
  again unless another attempt or a sign-out followed its request.
  `PictureInPicture.swift` is the model of Picture in Picture of one view, and
  `LayerFloating.swift` the controller of the platform behind it. The focused live view
  and playback each offer it with a button, and a view that stops brings its picture back.
  A focused view keeps the audio of the device quietly while it is focused, which an iPhone
  needs before it floats a picture, and runs in the background while its picture floats.
  Playback whose picture comes back while the app is in the background is paused. The
  playback keeps a pause that the background gave a player that played, and plays again
  once the app returns (`Playback.resume()`).
  A window that arrives while the app is away is held, its player opened and not played,
  and plays once the app returns.
  `Thumbnails.swift` is the strip of thumbnails of a window: twelve slots, each the
  keyframe of the main stream at the time `iris-client` places it, fetched two at once.
  A strip that is loaded again or cleared takes nothing of the load before it.
  `TimelineFills.swift` holds what the bar fills as values of the package. A `TimelineFill`
  is a part of the bar and its rectangle in the bar's coordinates. `TimelineFills.ground`
  gives the spans, then the events, then the ticks, and `TimelineFills.overlay` gives the
  range between the two marks when both are set, then each mark, then the playhead.
  `TimelineTouch.swift` holds what a drag on the bar does: one that moves along the bar
  seeks where it ends, and one that moves up or down does not. It holds how far a touch
  moves before the bar takes it as a drag, which leaves a column that scrolls its drags.
  `KeyframeImages.swift` makes the picture of a keyframe: it writes the answer to a file,
  reads it with `AVAssetImageGenerator`, and removes the file. The model of playback loads
  the strip when a window is ready and clears it when the window goes.
  `ExportDownload.swift` is the downloader of an export. It checks the head of the answer
  before it keeps any of the body, reports the bytes written, and hands the file to a check
  before it moves it into place. It holds an activity of the system while it runs, without
  which a Mac slows the download of an app that is not in front.
  `Export.swift` is the model of one export: its request and its checks from `iris-client`,
  its progress, a cancel, and its file under the name of `iris-client`. The file is kept
  once `iris-client` finds it whole, since the system ends a download cut short without an
  error.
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
- `IrisKit/Tests/LiveBytes/` — five messages of a live feed as the daemon builds them, which
  both test targets read. A test of `iris-ffi` builds the same five and reads the file. One
  is an init message whose parameter sets a platform decoder takes, for a session that a
  test plays through the sink of a view.
- `IrisKit/Tests/IrisKitTests/` — the tests of the hand-written Swift. `FixtureServer.swift` is
  an HTTP server on the loopback that the tests of the transport send to, and
  `LiveFixture.swift` a WebSocket server there for the tests of the live socket.
  `MemoryValues.swift` keeps in memory what the app keeps in its defaults, for the tests of
  the connection and of the store of layouts. A test makes no preference domain and
  leaves no file outside the temporary directory. The one exception reads `UserDefaults`
  under the fixed suite name `irisd-test` and a key that it removes, so the tests leave one
  preference file at most. `docs/research/15-apple-clients.md` §9.6 records why.
- `project.yml` — the XcodeGen description of the app target `Iris`, for iOS 27.0 and macOS
  27.0. `Iris.xcconfig` includes the signing file when it is there and names no team, no
  identifier, and no device.
- `Iris/` — the sources of the app. `IrisApp.swift` holds one connection and connects again at
  launch. Its scene is a single window on a Mac, where the app quits when the window closes.
  `RootView.swift` shows the view of each phase, and the wait on the local network. It tells
  the connection the scene of the app: its phase on an iPhone, and on a Mac whether the
  application is seen, from its occlusion state.
  `DiscoveryView.swift` is the sheet that adds a camera: it lists the cameras that the
  daemon finds on its network, and opens the form of the one a person picks, or of a typed
  stream URL. `AddCameraView.swift` is that form, with what a request says at its foot,
  outside the fields that scroll. The focused view removes a camera that the API added,
  after a question. A view keeps its title in the bar on an iPhone, and the strip of
  thumbnails lays each picture over its cell, so that no picture widens the view.
  `ConnectView.swift` takes the origin and the bearer and shows a refusal. `CamerasView.swift`
  shows the grid of live tiles, the open group, or the one focused camera, and says so when
  the origin is plain HTTP. `GroupView.swift` holds the view of an open group and the row of
  buttons that opens one, and `ArrangeView.swift` the sheet that orders the cameras and edits
  the groups. The sheet opens from the grid at its lists, and from an open group at the
  editor of that group. `CamerasView.swift` owns the sheet, so it stays open when an edit
  closes the group. `PictureView.swift` holds a tile and the focused view, each a picture
  under the caption of its state. A tile, a view of a group, and the focused view of a
  camera with sound each have the button of its sound. One mapping there gives both buttons
  the picture and the words of how a sound stands (`SoundSwitch.Standing`).
  `PictureLayer.swift` hosts the layer of a picture in a view. `PlaybackView.swift` holds the
  playback of a camera. It shows the picture of the player, the strip of thumbnails, and the
  timeline drawn in two canvases, one over the other. One is the ground of the window. Over it
  are the marks and the playhead, which alone are drawn again as the player plays. Each fills its
  rectangles of `TimelineFills`. It shows the
  controls of the window, and the buttons of the two marks of an export. A touch on a
  thumbnail seeks to its time. A row names the event at the playhead with the button that
  keeps or releases it, and opens the list of the events of the window, where a touch on
  one seeks to it. A last row starts
  the export of the marked range and shows its progress with a way to stop it. It hands
  the file to the share sheet of an iPhone or to a save panel of a Mac.
  On an iPhone held on its side the picture stands beside these rows, which are a column that
  scrolls. `TouchArea.swift` gives the label of a control of an iPhone a touch area of 44
  points each way at least, and the rows of playback use it.
  `Info.plist` holds the Local Network description and the transport-security exceptions: the
  private and shared ranges and the loopback that `iris-client` admits for plain HTTP. It
  names the audio background mode, without which an iPhone floats no picture.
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
the grid. Its picture is held half a second from its first frame, so that the frames behind
a keyframe, which arrive late, are shown at their pace. A camera with sound has a button
that turns the sound on and off. The sound is off at first, and plays against the picture
that is held. A tile of the grid shows each frame on arrival. A tile of a camera with sound
has a button for it too, any number of tiles sound at once, and a tile is held from the
first time its sound plays. The picture of the button says how the sound stands: off, on
and connecting, playing, or failing and tried again. VoiceOver and the tooltip of a Mac say
it in words. On a Mac each button of a bar that draws a picture alone has a tooltip.
The button of a camera that sends no sound is faint and says so.

A sheet arranges the cameras: it orders the tiles and makes groups of cameras, and both are
kept on the device for each daemon. A button over the grid opens a group, which shows its
cameras alone, on their main streams when it has four at most. A camera sounds in a group
as its tile did, and its tile sounds as the group left it. A camera whose stream has no
sound to play stays silent.

"Refresh", in the menu of the grid, asks the daemon for its cameras again. The grid stays
while the answer is on its way, under a small spinner. When the daemon lists the same
cameras, nothing changes: every picture plays on. When the list differs, as it does once a
camera is added or removed, the grid is made again. The pictures of the cameras that stay
play on, the sounds that were on stay on, and the open group stays open.

The sheet opens from the grid, and from an open group, where it starts at the editor of
that group. A name that the sheet refuses stays in its field, under the reason in red, and
the reason goes as the name is changed. A name typed in the editor of a group is given as
the editor is left, unless the sheet refuses it. An edit that empties or removes the open
group closes the group and leaves the sheet open.

A button of the focused view opens the recordings of its camera, on the last hour. The main
stream plays with its recorded sound, under a timeline that shows what was recorded and the
events. A touch on the timeline seeks to the time under it, or to an event within five
seconds of it. A menu picks 15 minutes, an hour, six hours, or 24 hours, and two buttons
step the window earlier or later. No live view runs while recordings are open.

On an iPhone held on its side the picture stands at the leading side, with the controls in a
column beside it. Each button there takes a touch over 44 points each way at least. VoiceOver
names each thumbnail by its time. It reads the time at the playhead as the value of the
timeline, and moves along it a twelfth of the window at a step.

On an iPhone the live views stop while the app is in the background, and start again when
it returns. A recording is paused there. One that played until then plays again when the
app returns, unless a person played or paused it meanwhile. A recording that was paused
before stays paused. Recordings that open while the app is away wait, and play when it
returns. A camera list that arrives while the app is in the background starts no live view
until the app returns. A Mac app does the same while it is not seen: its window is
minimised, hidden, wholly covered, or on another Space.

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

`just apple-ffi` builds `iris-ffi` alone as a static library for iOS, the iOS simulator,
and macOS, at the deployment targets iOS 27.0 and macOS 27.0. It merges the two simulator
libraries and the two macOS libraries, generates the Swift from the macOS library with the
generator that `iris-ffi` builds, and assembles the XCFramework. It puts the package under
`IrisKit/Generated/` only when it differs from the one there, and its last line says which.
A package that is the same keeps its modification times, so the builds that follow compile
no Swift again. It stops before any build when the graph of the binding holds a networking,
TLS, or C crate.

Run it after any change to `crates/iris-ffi` or to a crate it depends on. The generated Swift
and the library must come from one build: the design records an app built from stale generated
Swift that stopped at its start with "UniFFI API checksum mismatch"
(`docs/research/15-apple-clients.md` §3.5). Once the recipe has run, a build of the Swift needs
no Rust toolchain (§3.5).

## Checking the tree

`just apple-check` packages the binding as `just apple-ffi` does, so the Swift is checked
against the library of the same tree. It then runs `swift format lint --strict` over the
hand-written Swift, `swift test` over the package on macOS, and the same tests in an iPhone
simulator that it picks (§3.27 of the design). It then writes the Xcode
project and builds the app for macOS, the iOS simulator, and iOS, each signed with the team of
the signing file. It stops at once when that file is absent. It stops too when the tests or a
build print a warning of the compiler: neither command fails on one. Run it after any change
to this tree or to `crates/iris-ffi`: `just check` leaves it out, and CI has no Mac.

The suite `TimelineDrawCostTests` measures the bar's rectangles, their filling into a bitmap, and a
canvas render. It is off unless `IRIS_MEASURE` is `1`, and is measured in a release build, since a
debug build is slower (`docs/research/15-apple-clients.md` §11 has a figure of each).
`IRIS_MEASURE=1 swift test -c release -Xswiftc -enable-testing --package-path apple/IrisKit
--scratch-path target/apple-swiftpm-release --filter TimelineDrawCost` runs it and prints one line
per count of events with the rectangles and the medians of the ground, bitmap, and canvas.

The suite `LiveSilenceProbeTests` measures what the platform's WebSocket task does with a session
that is open and silent. It runs cases with the default timeouts, with a request timeout and a
session timeout, with messages and with pings, with a handshake that is never answered, and after
a cancel. It is off unless `IRIS_PROBE` is `1`; `IRIS_PROBE=1 swift test --package-path
apple/IrisKit --scratch-path target/apple-swiftpm --filter LiveSilenceProbe` runs it, prints one
line for each case, and takes over two minutes, since one case waits 130 seconds.

The signed macOS app is left at `target/apple-xcode/Build/Products/Release/Iris.app`. To work
in Xcode, run `xcodegen generate --spec apple/project.yml` and open the project it writes
beside that file, `Iris.xcodeproj`, which git ignores.

No test draws a view. The tests of the package cover the model the views draw, and the builds
show that the views compile with warnings as errors.

The tests run on macOS and in an iPhone simulator (`docs/research/15-apple-clients.md`
§3.27).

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
- `just apple-mac` builds the Mac app, hands them to it, and opens it. When the app cannot
  be opened, the recipe removes the file it left for it. A Mac app that is open takes them
  the moment they arrive, and keeps running the build it was started from: quit it first to
  run a build made since.

The app saves the bearer in the Keychain for that origin and shows the cameras live. A recipe
prints neither value and puts neither in an argument. With neither variable set, a recipe
hands over nothing and says so, and the form of the app takes typed values. One variable
without the other stops the recipe.

## Checking against a daemon

`just apple-live` fetches the camera list of a running daemon through the Swift transport and
passes it through the check of `iris-client`, in a test process on macOS. It then opens the live
feed of the sub stream, of the main stream, and of its sound when the camera has sound, one session
at a time. It reads thirty samples of each through the live decoder. It notes what each init
segment configured. It fetches the last ten minutes of the sub stream as a recording and passes
each answer through its check. It reads the events of a day of that camera page after page and
passes each answer through its check. It downloads an export of a minute of that camera's main
stream through the app's export and finds it whole. The same two variables name the daemon:
`IRISD_API` its origin, and `IRISD_TOKEN` its bearer.

The recipe prints neither value and puts neither in an argument. It stops when either is missing.
A failure of the suite shows an error of the platform as its code, such as `transport(-1004)`
when nothing listens. It shows an origin that the client refuses as `origin`, without the client's
words, which can name the host. The suite it runs, `LiveDaemon`, is skipped in every other run of
the tests.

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
