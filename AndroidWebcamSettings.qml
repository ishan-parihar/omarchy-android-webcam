import QtQuick
import Quickshell
import Quickshell.Io
import qs.Ui
import qs.Commons
import qs.Commons as Commons

import "Model.js" as Model

// The settings panel's body, built by the bar widget's KeyboardPanel.
//
// It is a separate file so it stays out of the bar's own object tree until
// the panel first opens: a bar widget is created on every monitor, and
// building the whole settings surface with it would spend memory and
// startup time on a surface the user may never open.
//
// Everything shown is read back from the CLI rather than remembered from
// what this panel last clicked. The GUI app, the CLI and this panel can all
// change the stream, so a remembered click is state that can be stale and
// lie.
Item {
  id: root

  // The panel sizes its card from the content's implicit height. An Item has
  // none, so without this the surface collapses to nothing and the panel
  // opens as an empty card the width of the screen.
  implicitHeight: column.implicitHeight

  property var bar: null
  property color foreground: Commons.Color.foreground
  property string fontFamily: Style.font.family
  property var status: ({})
  property string cli: "android"

  // The phone connection, read by the bar widget on its slow timer.  The
  // panel does not read it itself: two surfaces asking the same question get
  // two answers, and the icon's tooltip and this panel would disagree.
  property var deviceStatus: ({})
  // A function, not a call.  `onRefreshDevice: barWidget...()` would run at
  // build time and leave the property holding undefined.  See onRequestStop.
  property var onRefreshDevice: null
  readonly property var device: Model.deviceState(deviceStatus)

  // What a connect is doing, and what it said. Both answers matter: a
  // connect is slow (it sweeps for the port the phone drew this time, and
  // waits out an authorization prompt on the phone's own screen), and a
  // failure that says only "failed" leaves the user with nothing to check.
  property bool connecting: false
  property string connectNote: ""

  // Set by the bar widget, which owns the start and stop processes, so the
  // panel's primary action routes through the same code the bar icon uses.
  property var onRequestStart: null
  property var onRequestStop: null
  // New settings under a running stream, which means a restart: the widget
  // owns the start and stop processes, so it is the widget that sequences
  // them.
  property var onRequestRestart: null

  readonly property var state: Model.streamState(status)
  readonly property var running: Model.runningSettings(status)

  // The settings a start would use: a running stream's argv when one is
  // running, the saved choices otherwise.
  //
  // These are read-only on purpose.  They are a view of two sources --
  // the running stream and the settings file -- and a control that
  // assigned to them would break the binding to that source, so the
  // panel would stop reflecting the truth after the first click.  The
  // controls call choose() instead, which writes the file and lets the
  // FileView feed the change back.
  readonly property string facing: running && running.facing ? running.facing : saved("facing", "front")
  readonly property string size: running && running.size ? running.size : saved("size", "1280x720")
  readonly property string fps: running && running.fps ? running.fps : saved("fps", "30")
  readonly property string bitRate: running && running.bitRate ? running.bitRate : saved("bitRate", "8M")
  readonly property bool torch: running ? running.torch : saved("torch", false)
  readonly property bool audio: running ? running.audio : saved("audio", false)

  property var savedSettings: ({})

  function saved(key, fallback) {
    var v = savedSettings[key];
    return (v === undefined || v === null) ? fallback : v;
  }

  // The phone's cameras, as rows the controls can render.
  property var cameras: []
  readonly property var currentCamera: {
    for (var i = 0; i < cameras.length; i++) {
      if (cameras[i].facing === root.facing) return cameras[i];
    }
    return {};
  }
  readonly property var sizeChoices: Model.practicalSizes(currentCamera)
  readonly property var fpsNumbers: Model.fpsChoices(currentCamera)

  // The host's own cameras, from the PipeWire graph. This is the part that
  // makes the phone usable as a webcam: an app picks a device from this
  // list, and the phone has to be one of the entries and be the one the
  // system picks.
  property var hostCameras: []
  readonly property bool hasHostCamera: hostCameras.length > 0

  // --- is the CLI there at all? -----------------------------------------------
  //
  // Every control on this panel runs the CLI. Without it the panel would
  // still look like it was working while nothing happened, so this is asked
  // once at load and on every open, and a missing CLI is the one state
  // where the panel says so instead of offering controls that do nothing.
  property bool cliMissing: false

  Process {
    id: whichProc
    command: ["sh", "-c", "command -v " + root.cli]
    stdout: StdioCollector {
      onStreamFinished: root.cliMissing = (text.trim() === "")
    }
    onExited: function(exitCode) {
      root.cliMissing = (exitCode !== 0)
    }
  }

  // Re-asked on every open, because the CLI can be installed or uninstalled
  // while the shell runs, and a stale answer here is the worst one to have.
  function recheckCli() {
    if (!whichProc.running) whichProc.running = true
  }

  // --- reads -----------------------------------------------------------------
  //
  // Every read is an argv array. Nothing is interpolated into a shell
  // string, so a value that came from a device cannot be interpreted as
  // shell syntax.
  Process {
    id: statusProc
    command: [root.cli, "webcam", "status", "--json"]
    stdout: StdioCollector {
      onStreamFinished: {
        root.status = Model.parseJsonObject(text)
        // The CLI answered, so it exists regardless of what it said.
        if (text.trim() !== "") {
          root.cliMissing = false
          recheckCli()
        }
      }
    }
    onExited: function(exitCode) {
      // Nonzero is a normal answer here: the CLI exits nonzero when
      // nothing is streaming. 127 is a missing CLI.
      if (exitCode === 127) root.cliMissing = true
    }
  }

  Process {
    id: cameraProc
    // `webcam sizes`, not `webcam list`: the list form reports each
    // camera's largest size only, so the pickers could only offer the
    // generic preferred list.  The sizes form carries the full set the
    // camera supports, which is what lets the size and frame-rate
    // choices be the phone's real ones.
    command: [root.cli, "webcam", "sizes", "--json"]
    stdout: StdioCollector {
      onStreamFinished: {
        var report = Model.parseJsonObject(text);
        root.cameras = Model.phoneCameras(report.cameras);
      }
    }
  }

  // One read of the PipeWire graph gives both the cameras and the default,
  // so the list and the marker cannot disagree about which row is picked.
  Process {
    id: pipewireProc
    command: ["pw-dump"]
    stdout: StdioCollector {
      onStreamFinished: {
        var dump = text;
        root.hostCameras = Model.markDefaultSource(Model.hostCameras(dump), dump);
      }
    }
  }

  // --- connecting the phone -----------------------------------------------
  //
  // One button, and no address to choose. The skill's CLI already does the
  // whole search: it asks the mDNS group, it remembers the last address
  // that worked, and it sweeps the neighborhood for the port the phone
  // drew this time. Offering the user a list of addresses would be offering
  // them a choice only the CLI can make, with a failure mode for every one
  // they pick wrong -- so it is not offered.
  //
  // The call is an argv array like every other one here, so nothing an
  // address off the network could contain is read as shell syntax.

  Process {
    id: connectProc
    command: [root.cli, "connect", "--json"]
    stdout: StdioCollector {
      onStreamFinished: {
        var report = Model.parseJsonObject(text);
        // Nothing on success: the phone line above turns into
        // "Connected: <model>", which is the same news said once.  A
        // "Connected." note under it is a second answer to a question the
        // panel has already answered.
        if (report.ok === true) {
          root.connectNote = "";
        } else {
          // The CLI's own reason, which names the endpoint it tried and
          // what it heard, rather than "failed".
          var errors = Model.isPlainArray(report.errors) ? report.errors : [];
          var last = errors.length ? errors[errors.length - 1] : null;
          var why = (last && typeof last === "object" && typeof last.reason === "string")
            ? last.reason : "Nothing answered.";
          root.connectNote = "Could not connect: " + why
              + " Check the phone is on the same network with wireless debugging on.";
        }
      }
    }
    onExited: function(exitCode) {
      root.connecting = false;
      // The connection, or the failure of it, changes what the widget
      // reads, so the widget is asked for its answer rather than left to
      // catch up on its own clock.
      if (root.onRefreshDevice) root.onRefreshDevice();
    }
  }

  function connectPhone() {
    if (connectProc.running) return;
    // Without the CLI a sweep cannot answer, and saying "nothing
    // answered" would send the user to the network instead of at the
    // install they need.
    if (root.cliMissing) {
      root.connectNote = "The 'android' command is not installed, so there is nothing to search with.";
      return;
    }
    root.connectNote = "Looking for the phone... It can take a minute, because "
        + "the phone picks a new port every time.";
    root.connecting = true;
    connectProc.running = true;
  }

  // Everything that has to be re-read when the panel opens.
  //
  // The panel's content is built the first time it opens and then kept, so
  // `visible` never changes on a later open and an onVisibleChanged handler
  // never fires.  The bar widget therefore calls this from its own open
  // signal, which fires every time.
  function refreshOnOpen() {
    if (root.cliMissing || !whichProc.running) recheckCli();
    if (root.onRefreshDevice) root.onRefreshDevice();
    // The panel is the surface that fixes a missing phone, so on an open
    // with no phone it goes looking without being asked.
    if (!root.device.connected) connectPhone();
  }

  // Keep trying on the panel's own clock, but only while the panel is open
  // and there is no phone: a network sweep every few seconds is expensive,
  // and it is pointless once the thing it is looking for is connected.
  Timer {
    interval: 90000
    running: root.visible && !root.device.connected && !root.connecting
    repeat: true
    onTriggered: connectPhone()
  }

  // A fast poll for the stream, a slow one for the rest. A phone that goes
  // to sleep is worth noticing within seconds; a newly plugged camera is
  // not, and the reads are not free.
  Timer {
    interval: 4000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: if (!statusProc.running) statusProc.running = true
  }

  Timer {
    interval: 15000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: {
      if (!cameraProc.running) cameraProc.running = true;
      if (!pipewireProc.running) pipewireProc.running = true;
    }
  }

  // The CLI's existence is checked once here (and again on every open, from
  // refreshOnOpen at the bottom of this file), because the CLI can be
  // installed or removed while the shell keeps running and a stale answer is
  // the worst one to carry.

  // --- the settings file -----------------------------------------------------
  //
  // The settings live in one file that BOTH the panel and the durable
  // service read.  That is the whole point: the service restarts the
  // stream when the phone sleeps, and if it carried its own copy of the
  // camera choice the stream would come back with the camera the user had
  // changed away from.
  //
  // It lives in the state directory beside the CLI's own logs, so removing
  // the plugin leaves nothing behind in ~/.config.  Written through a
  // FileView with atomic writes, so a shell reload that lands mid-write
  // cannot truncate it.
  FileView {
    id: settingsFile
    path: root.settingsPath
    watchChanges: true
    atomicWrites: true
    // onFileChanged says the file changed, not that `text()` has the new
    // contents: it still holds the old read until reload() runs.  Reading
    // it there kept the panel on a stale snapshot, so a second click
    // rebuilt the whole settings object from the old values and silently
    // reverted the first one.
    onLoaded: root.savedSettings = Model.parseJsonObject(text())
    onLoadFailed: root.savedSettings = ({})
    onFileChanged: reload()
  }

  readonly property string settingsPath:
      Model.statePath(Quickshell.env("XDG_STATE_HOME"), "webcam-settings.json")

  // --- writes ----------------------------------------------------------------
  //
  // The choice is recorded before the CLI is invoked, so a stream that dies
  // still leaves the panel showing what was asked for rather than the
  // previous choice. The CLI then validates the arguments and refuses
  // before anything runs, so a bad value can never be recorded as if it
  // worked.
  // Record one choice.
  //
  // The effective values above are read-only views, so a control cannot
  // assign to them without destroying the binding that keeps the panel
  // honest.  This builds the whole settings object, replaces the one
  // key, and writes it: the FileView reloads it and every binding
  // updates from the file, which is also what the service reads.
  //
  // The base is the settings the file holds, not the running stream's
  // argv.  While a stream is up the effective values describe what that
  // stream is doing, and a restart takes a moment the 4-second status
  // poll has not caught up with yet: building from the stream would undo
  // a change written by an earlier click in the same burst.  When the
  // stream is down the two are the same object, so nothing else moves.
  //
  // Changing one of these while the stream runs has to be more than a
  // write: a running stream is doing what its argv says, so the choice
  // takes effect by restarting it.  A panel that accepted the click and
  // changed nothing under a live picture would be a control that lies.
  function choose(key, value) {
    var out = {
      facing: saved("facing", "front"),
      size: saved("size", "1280x720"),
      fps: saved("fps", "30"),
      bitRate: saved("bitRate", "8M"),
      torch: saved("torch", false),
      audio: saved("audio", false)
    };
    out[key] = value;
    root.savedSettings = out;
    settingsFile.setText(JSON.stringify(out, null, 2) + "\n");
    // No CLI, no restart: the choice is recorded for the next start, and
    // the panel's own missing-CLI note above says why nothing happened.
    if (root.state.streaming && root.onRequestRestart && !root.cliMissing) {
      root.onRequestRestart(out);
    }
  }

  // Whether the durable service is the camera's owner.
  //
  // The bar widget answers this, because it is the thing that routes a
  // click to the service or to the CLI.  The panel does not ask systemd
  // itself: two surfaces asking the same question can get two answers,
  // and then the button and the message disagree.
  property bool serviceOwns: false

  // Start and stop.
  //
  // The panel records the choice, then asks the bar widget to act.  The
  // widget drives the service when there is one and the CLI otherwise.
  function start() {
    if (root.cliMissing) return;
    if (root.onRequestStart) {
      root.onRequestStart(Model.argvFrom({
        facing: root.facing, size: root.size, fps: root.fps,
        bitRate: root.bitRate, torch: root.torch, audio: root.audio
      }));
    }
  }

  function stop() {
    if (root.cliMissing) return;
    if (root.onRequestStop) root.onRequestStop();
  }

  // Make the phone the camera the host's apps use.
  //
  // PipeWire holds a default video source by node id. This sets it, which
  // is what makes a browser or a conferencing app pick the phone when the
  // user chooses the default camera.
  Process {
    id: useProc
    property int sourceId: -1
    command: sourceId >= 0 ? ["wpctl", "set-default", String(sourceId)] : ["true"]
    stdout: StdioCollector {
      onStreamFinished: if (!pipewireProc.running) pipewireProc.running = true
    }
  }

  // The preview window. WAYLAND_DISPLAY is inherited from the shell, so only
  // the video driver has to be named: without it SDL looks for X11, finds
  // none, and ffplay exits before it draws anything.
  Process {
    id: previewProc
    command: ["ffplay", "-f", "v4l2", "-i", "/dev/video0",
              "-window_title", "Phone camera", "-loglevel", "error",
              "-x", "960", "-y", "540"]
    environment: ["SDL_VIDEODRIVER=wayland"]
  }

  // Read a frame back from the device. A running process is not proof.
  Process {
    id: frameProc
    command: [root.cli, "webcam", "capture", "--output",
              Model.statePath(Quickshell.env("XDG_STATE_HOME"), "frame.png"),
              "--json"]
    stdout: StdioCollector {
      onStreamFinished: {
        var report = Model.parseJsonObject(text);
        root.frameResult = report;
        if (report.ok) root.lastFrameAt = Date.now();
      }
    }
  }

  // What the last capture found.
  //
  // The brightness is the part that matters.  A black frame is a valid
  // frame: the right size, the right format, plenty of bytes.  Every
  // check that counts bytes says the camera works.  Only a measurement
  // of the picture itself says there is nothing in it, and on this
  // device the back camera produces exactly that.
  property var frameResult: ({})
  property double lastFrameAt: 0

  readonly property bool frameIsBlack:
      !!(frameResult && frameResult.brightness && frameResult.brightness.black)
  readonly property string frameMean:
      (frameResult && frameResult.brightness && frameResult.brightness.mean !== undefined)
        ? String(frameResult.brightness.mean) : ""
  readonly property string frameSpread:
      (frameResult && frameResult.brightness && frameResult.brightness.spread !== undefined)
        ? String(frameResult.brightness.spread) : "unknown"

  // The first build of this panel is the first time it opens, so this is the
  // one path that is guaranteed to run then: the bar widget's open signal
  // fires before the content exists, so it cannot be the only way in.
  Component.onCompleted: refreshOnOpen()

  // A preview left open over a stopped stream shows the last frame the
  // loopback kept, which looks like a live camera that is not.  The
  // stream's own status is the signal that it ended, so the window goes
  // with it rather than waiting for a click that may never come.
  onStatusChanged: {
    if (!state.streaming && previewProc.running) previewProc.running = false;
  }

  // --- the UI ----------------------------------------------------------------

  Column {
    id: column
    // The width follows the parent, but the height is this column's own:
    // it is what the panel measures to size the card. Anchoring the height
    // would make the column as tall as the panel, which is the thing being
    // measured, and the card would never grow past the inset.
    width: parent.width
    spacing: Style.spacing.xl

    // --- header -----------------------------------------------------------
    Text {
      textFormat: Text.PlainText
      text: root.state.state === "live"
        ? "Live on " + (root.state.sink || "the loopback device")
        : (root.state.state === "no-signal"
          ? "Running, no frames"
          : "Idle")
      color: root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.title
      font.bold: true
      width: parent.width
    }

    // What the stream is putting on the loopback, and only while something
    // is streaming: the format is the running stream's own output, and an
    // idle loopback's leftover format describes nothing.
    Text {
      visible: root.state.streaming && root.state.format !== ""
      textFormat: Text.PlainText
      text: root.state.format
      color: Qt.darker(root.foreground, 1.4)
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      width: parent.width
    }

    // The picture's own measurement, straight from the same status read.
    // The number is what separates "the stream is running" from "the
    // stream is running with a picture in it": the CLI's flat-fill rule
    // is a spread below 2, and a real frame, even a dark one, is well
    // above it.  It is already computed on every 4-second poll, so this
    // is the measurement shown rather than measured again.
    Text {
      visible: root.state.streaming && root.state.spread !== null
      textFormat: Text.PlainText
      text: "Picture spread " + root.state.spread + " of 255, which the CLI calls "
          + (root.state.frame ? "a real picture." : "a flat fill: below 2 is nothing arriving.")
      color: root.state.frame ? Commons.Color.accent : Commons.Color.urgent
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      wrapMode: Text.WordWrap
      width: parent.width
    }

    // --- the preview window -----------------------------------------------
    //
    // A real window, because the picture is the one thing this panel cannot
    // draw itself. Quickshell blackholes QtMultimedia, so a media player in
    // QML does not work; a still refreshed on a timer is a slideshow, and it
    // stutters, which is what the first version was and it showed. ffplay
    // opens a window over the loopback device and shows the stream itself,
    // at the rate the phone sends it.
    Button {
      width: root.width
      // A toggle, not a one-shot: ffplay holds the loopback open for as
      // long as it runs, and a preview the user cannot close is a window
      // they have to hunt down to stop.  Closing it is always allowed,
      // even when the stream has already stopped under it.
      text: previewProc.running ? "Close the preview" : "Show the preview"
      iconText: ""
      accent: Commons.Color.accent
      fontFamily: root.fontFamily
      fontSize: Style.font.body
      leftAlign: true
      focusable: true
      enabled: previewProc.running || root.state.streaming
      // The kit's Button paints no disabled state, so a button that cannot
      // be pressed would look exactly like one that can. The label is
      // dimmed to the caption's level to say so, because the click that
      // does nothing is the thing the dim is there to prevent.
      foreground: enabled ? root.foreground : Qt.darker(root.foreground, 1.6)
      onClicked: previewProc.running = !previewProc.running
    }

    Text {
      visible: !root.state.streaming
      textFormat: Text.PlainText
      text: "Start the webcam, then open the preview window to see the picture from the phone."
      color: Qt.darker(root.foreground, 1.5)
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      wrapMode: Text.WordWrap
      width: parent.width
    }

    // --- the phone ---------------------------------------------------------
    //
    // The rest of this panel is about the camera, and none of it works
    // without a phone.  Discovering and connecting one is the skill's own
    // job, so this panel runs the same CLI the skill does instead of a
    // second discovery that could answer differently and be believed.
    PanelSectionHeader {
      text: "Phone"
      foreground: root.foreground
      fontFamily: root.fontFamily
    }

    Text {
      textFormat: Text.PlainText
      text: root.device.connected
        ? ("Connected: " + root.device.model + (root.device.device !== "" ? " (" + root.device.device + ")" : ""))
        : (root.device.anyDevice
          ? "A phone is attached but not authorized. Check its screen for a prompt."
          : "No phone connected. Everything below needs one.")
      color: root.device.connected ? Commons.Color.accent : Commons.Color.urgent
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      wrapMode: Text.WordWrap
      width: parent.width
    }

    // The one button, and it is there only when it is needed.  No address
    // to pick, no port to know: the CLI's own search decides, and the panel
    // reports what it said.  While a phone is connected the line above
    // already says so, and a "Reconnect the phone" button over it is a
    // second thing saying the same thing -- so it goes away, and comes back
    // by itself the moment the phone drops.
    Button {
      width: root.width
      visible: !root.device.connected
      text: root.connecting ? "Connecting..." : "Connect the phone"
      iconText: ""
      foreground: root.foreground
      accent: Commons.Color.accent
      fontFamily: root.fontFamily
      fontSize: Style.font.body
      leftAlign: true
      focusable: true
      onClicked: connectPhone()
    }

    // What a connect said, and only while the phone is still missing.  A
    // note that outlives the thing it describes is worse than no note: the
    // panel kept saying "Looking for the phone..." over a line that said
    // the phone was connected, because another path had found it while this
    // command was still sweeping.  The header line is the answer once there
    // is one, so the note gets out of its way.
    Text {
      visible: root.connectNote !== "" && !root.device.connected
      textFormat: Text.PlainText
      text: root.connectNote
      color: Qt.darker(root.foreground, 1.5)
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      wrapMode: Text.WordWrap
      width: parent.width
    }

    // --- no CLI ------------------------------------------------------------
    //
    // Every control here runs the CLI.  Without it the panel would look
    // like it was working while nothing happened, so this is said plainly
    // and the rest of the panel is hidden rather than left as dead
    // controls.
    Text {
      visible: root.cliMissing
      textFormat: Text.PlainText
      text: "The 'android' command is not installed, so these controls cannot work. Install the android-scrcpy-control skill and reopen this panel."
      color: Commons.Color.urgent
      font.family: root.fontFamily
      font.pixelSize: Style.font.body
      wrapMode: Text.WordWrap
      width: parent.width
    }

    Text {
      visible: root.state.state === "no-signal"
      textFormat: Text.PlainText
      text: root.state.detail
      color: Commons.Color.urgent
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      wrapMode: Text.WordWrap
      width: parent.width
    }

    // --- start / stop ------------------------------------------------------
    //
    // Button, not PanelActionButton: the action's label is words, and
    // PanelActionButton is the small icon button for a row's inline action.
    Button {
      id: primaryAction
      width: root.width
      text: root.state.streaming ? "Stop the webcam" : "Start the webcam"
      iconText: root.state.streaming ? "󰅖" : "󰄀"
      foreground: root.foreground
      accent: Commons.Color.accent
      fontFamily: root.fontFamily
      fontSize: Style.font.subtitle
      focusable: true
      onClicked: root.state.streaming ? root.stop() : root.start()
    }

    // Who owns the camera matters, because it decides what the button
    // above does.  Saying so removes the only confusing case: the user
    // clicks Stop, the button appears to do nothing for a moment, and the
    // stream comes back a second later because the service restarted it.
    Text {
      visible: root.serviceOwns && root.state.streaming
      textFormat: Text.PlainText
      text: "The webcam service owns this stream, so it restarts it if the phone's camera goes away. Stopping it here stops the service too."
      color: Qt.darker(root.foreground, 1.5)
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      wrapMode: Text.WordWrap
      width: parent.width
    }

    PanelSeparator { foreground: root.foreground }

    // --- the host's own camera ----------------------------------------------
    // The point of the plugin. A phone that streams but is not the camera
    // the system picks is a webcam no app will use.
    PanelSectionHeader {
      text: "Camera on this PC"
      foreground: root.foreground
      fontFamily: root.fontFamily
    }

    Text {
      textFormat: Text.PlainText
      text: "Pick which camera your apps use. This PC has no built-in camera, so the phone is the one that shows here."
      color: Qt.darker(root.foreground, 1.5)
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      wrapMode: Text.WordWrap
      width: parent.width
    }

    Repeater {
      model: root.hostCameras

      delegate: Button {
        required property var modelData
        required property int index
        // A full-width row, because the name of a camera is the whole
        // content of the row.
        width: root.width
        leftAlign: true
        // The row the system will pick is marked, because the list alone
        // does not say which entry a browser will choose.
        text: (modelData.default ? "●  " : "○  ") + modelData.name
        selected: modelData.default
        foreground: modelData.default ? Commons.Color.accent : root.foreground
        accent: Commons.Color.accent
        fontFamily: root.fontFamily
        fontSize: Style.font.body
        tooltipText: modelData.device !== "" ? modelData.device : modelData.nodeName
        focusable: true
        onClicked: {
          useProc.sourceId = modelData.id;
          useProc.running = true;
        }
      }
    }

    Text {
      visible: !root.hasHostCamera
      textFormat: Text.PlainText
      text: "No camera is registered on this PC yet. Start the stream and the phone will appear here."
      color: Qt.darker(root.foreground, 1.5)
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      wrapMode: Text.WordWrap
      width: parent.width
    }

    PanelSeparator { foreground: root.foreground }

    // --- the phone's camera --------------------------------------------------
    PanelSectionHeader {
      text: "Phone camera"
      foreground: root.foreground
      fontFamily: root.fontFamily
    }

    Text {
      visible: root.state.streaming
      textFormat: Text.PlainText
      text: "These are read from the running stream. Changing one restarts it."
      color: Qt.darker(root.foreground, 1.5)
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      wrapMode: Text.WordWrap
      width: parent.width
    }

    ButtonGroup {
      width: parent.width
      options: Model.facingChoices(root.cameras)
      value: root.facing
      foreground: root.foreground
      accent: Commons.Color.accent
      fontFamily: root.fontFamily
      onChanged: function(v) { root.choose("facing", v); }
    }

    ButtonGroup {
      width: parent.width
      options: root.sizeChoices.map(function(s) { return { value: s, label: s }; })
      value: root.size
      foreground: root.foreground
      accent: Commons.Color.accent
      fontFamily: root.fontFamily
      onChanged: function(v) { root.choose("size", v); }
    }

    ButtonGroup {
      width: parent.width
      options: root.fpsNumbers.length
        ? root.fpsNumbers.map(function(n) { return { value: String(n), label: n + " fps" }; })
        : [{ value: "30", label: "30 fps" }]
      value: root.fps
      foreground: root.foreground
      accent: Commons.Color.accent
      fontFamily: root.fontFamily
      onChanged: function(v) { root.choose("fps", v); }
    }

    ButtonGroup {
      width: parent.width
      options: Model.bitRateChoices()
      value: root.bitRate
      foreground: root.foreground
      accent: Commons.Color.accent
      fontFamily: root.fontFamily
      onChanged: function(v) { root.choose("bitRate", v); }
    }

    Text {
      textFormat: Text.PlainText
      text: "Higher looks better on a good connection. It costs battery and heat on the phone."
      color: Qt.darker(root.foreground, 1.5)
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      wrapMode: Text.WordWrap
      width: parent.width
    }

    PanelSeparator { foreground: root.foreground }

    // One setting per tile, the switch on the title row, so the two of
    // them are the same shape: a label with its control, and a paragraph.
    SettingTile {
      width: parent.width
      label: "Torch"
      description: "The camera light. Back camera only. Changing it restarts the stream, because a running stream is doing what its argv says."
      checked: root.torch
      foreground: root.foreground
      accent: Commons.Color.accent
      fontFamily: root.fontFamily
      onClicked: root.choose("torch", !root.torch)
    }

    SettingTile {
      width: parent.width
      label: "Phone microphone"
      description: "Forward the phone's microphone too. It is routed through a null sink, so it does not play out your speakers. Changing it restarts the stream."
      checked: root.audio
      foreground: root.foreground
      accent: Commons.Color.accent
      fontFamily: root.fontFamily
      onClicked: root.choose("audio", !root.audio)
    }

    PanelSeparator { foreground: root.foreground }

    // --- proof --------------------------------------------------------------
    // A running process is not proof, which is the whole reason this plugin
    // reports frames and not processes.
    Button {
      width: root.width
      text: "Save a frame"
      iconText: "󰋢"
      foreground: root.foreground
      accent: Commons.Color.accent
      fontFamily: root.fontFamily
      fontSize: Style.font.body
      focusable: true
      onClicked: if (!frameProc.running) frameProc.running = true
    }

    // The result of the last capture.  A black frame is reported as a
    // failure rather than a success, because a valid 1280x720 frame with
    // nothing in it is exactly what this device's back camera produces,
    // and every other check says it is working.
    Text {
      visible: root.frameResult && root.frameResult.ok === true
      textFormat: Text.PlainText
      text: root.frameIsBlack
        ? "The frame is black. The stream is running, but this camera is not sending a picture."
        : ("The frame looks right. Mean brightness " + root.frameMean + " of 255, spread "
           + root.frameSpread + " of 255.")
      color: root.frameIsBlack ? Commons.Color.urgent : Commons.Color.accent
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      font.bold: true
      wrapMode: Text.WordWrap
      width: parent.width
    }

    Text {
      visible: root.frameResult && root.frameResult.ok === false
      textFormat: Text.PlainText
      text: "No frame: " + (root.frameResult.detail || "the capture failed")
      color: Commons.Color.urgent
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      wrapMode: Text.WordWrap
      width: parent.width
    }

    Text {
      textFormat: Text.PlainText
      text: "Saves to " + Model.statePath(Quickshell.env("XDG_STATE_HOME"), "frame.png")
      color: Qt.darker(root.foreground, 1.5)
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      wrapMode: Text.WordWrap
      width: parent.width
    }
  }
}
