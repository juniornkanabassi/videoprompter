#if os(macOS)
import PrompterCore
import SwiftUI

struct IPadRemoteView: View {
  @ObservedObject var link: IPadCameraSender
  @ObservedObject var store: AppStore = .shared
  var stateOverride: PadRemote.State?
  private var currentState: PadRemote.State? { stateOverride ?? link.iPadState }
  private var focusActive: Bool { currentState?.activeCleanLook == .scriptOnly }
  private var cleanLook: PadRemote.CleanLook { currentState?.activeCleanLook ?? currentState?.look?.cleanLook ?? .pictureOnly }
  var startsLink = true
  var previewOverride: CGImage?
  var panelOverride: String?
  var devicesOverride: [IPadCameraSender.WiFiDevice]?
  @State private var devicesOpen = false
  @State private var renaming = false
  @State private var newName = ""
  @State private var selectedMac: UUID?
  @State private var dragging: Double?
  @State private var pendingGuides: (guides: CameraGuides, at: Date)?
  @State private var textOpen = false
  @State private var zebraAdjustOpen = false
  @State private var colourAdjustOpen = false
  @State private var pendingSend: (UUID, String)?
  @State private var message: String?
  private let yellow = AlphaStyle.accent

  var body: some View {
    GeometryReader { geometry in
    VStack(spacing: Space.md) {
      if let state = currentState {
        if state.activeCleanLook == nil { status(state) }
        ZStack(alignment: .bottomTrailing) {
          if state.activeCleanLook != nil && cleanLook == .pictureOnly || state.cameraOnly == true || state.presenting == nil || (state.activeCleanLook == nil && (state.pictureMode == .monitorOnly || state.look?.scriptVisible == false)) {
            liveCamera
          } else {
            if (state.pictureMode == .behindScript || state.activeCleanLook != nil) && !focusActive { liveCamera.opacity(state.activeCleanLook != nil && cleanLook == .pictureOnly ? 1 : 1 - InputValidation.videoDimming.repair(state.look?.videoDimming ?? 0.5)) }
            VStack(spacing: 0) {
              IPadReplicaView(state: state) { link.send(.seek(word: $0 + 1)) }
              if state.activeCleanLook == nil {
              HStack(spacing: Space.md) {
                Text("Reading position").font(.caption).foregroundStyle(.secondary)
                Slider(value: Binding(get: { dragging ?? Double(state.word) }, set: { dragging = $0 }), in: 1...Double(max(2, state.words))) { editing in
                  if !editing, let value = dragging { link.send(.seek(word: Int(value.rounded()))); dragging = nil }
                }.labelsHidden().accessibilityLabel("Reading position")
                  .disabled(state.words < 2 || state.editing == true)
              }.padding(.horizontal, Space.md).padding(.bottom, Space.sm)
              }
            }
            if state.activeCleanLook == nil && state.pictureMode != .behindScript && state.pictureMode != .off && !focusActive {
              liveCamera.frame(width: 192, height: 108).padding(Space.md) // grid: ok 16:9 camera thumbnail
            }
          }
        }
        .overlay(alignment: .trailing) {
          if state.activeCleanLook == nil || state.look?.keepMicMeter != false {
          IPadReplicaMeter(meter: state.voiceSource == "iPad" ? link.iPadMicMeter : link.micMeter,
            name: Self.microphoneName(state), isListening: state.micOn ?? true)
            .frame(width: MicMeterView.stripWidth(typeScale: 1))
            .padding(.top, 48).padding(.bottom, 48).padding(.trailing, Space.sm)
            .allowsHitTesting(false)
          }
        }.background(.black).clipShape(RoundedRectangle(cornerRadius: Space.md))

        if let reason = state.rejectionReason ?? message { Text(reason).foregroundStyle(.orange) }
        RelayNotice(relay: link.relay)
        if state.activeCleanLook != nil {
          Button("Exit Clean · Esc") { leaveClean() }
            .keyboardShortcut(.escape, modifiers: [])
            .buttonStyle(.bordered).clipShape(Capsule())
        }
        setupBar(state)
      } else {
        IPadConnectPanel(link: link).frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .background {
      if let state = currentState, state.presenting != nil, state.cameraOnly != true {
        HStack {
          Button("Show controls") { leaveClean() }.keyboardShortcut(.escape, modifiers: [])
          Button("Previous passage") { link.send(.previousPassage) }.keyboardShortcut(.leftArrow, modifiers: [])
          Button("Next passage") { link.send(.nextPassage) }.keyboardShortcut(.rightArrow, modifiers: [])
          Button("Previous paragraph") { link.send(.previousPassage) }.keyboardShortcut(.upArrow, modifiers: [])
          Button("Next paragraph") { link.send(.nextPassage) }.keyboardShortcut(.downArrow, modifiers: [])
        }.hidden().disabled(state.editing == true).accessibilityHidden(true)
      }
    }
    .frame(width: geometry.size.width, height: geometry.size.height)
    }
    .overlay(alignment: .bottomTrailing) {
      if let state = currentState, let panelOverride {
        Group {
          if panelOverride == "devices" { deviceChoices(state).padding(Space.lg).frame(width: 400) }
          else if panelOverride == "camera" { VStack(alignment: .leading, spacing: Space.md) { cameraMenu(state) }.padding(Space.lg).frame(width: 400) }
          else if panelOverride == "microphone" { VStack(alignment: .leading, spacing: Space.md) { voiceMenu(state) }.padding(Space.lg).frame(width: 400) }
          else { ScrollView { adjustControls(state).padding(Space.lg) }.frame(width: 460, height: 560) }
        }.background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: Space.md))
          .shadow(radius: Space.md).padding(Space.lg)
      }
    }
    .padding(Space.md)
    .background(Color(red: 30/255, green: 30/255, blue: 31/255))
    .tint(yellow).preferredColorScheme(.dark)
    .frame(minWidth: 760, idealWidth: 960, maxWidth: .infinity, minHeight: 500, idealHeight: 720, maxHeight: .infinity)
    .alert("Rename iPad", isPresented: $renaming) {
      TextField("iPad name", text: $newName)
      Button("Rename") { link.send(.rename(PadIdentity.cleanName(newName))) }
      Button("Cancel", role: .cancel) {}
    } message: { Text("The name is saved on the iPad and shown to nearby Macs.") }
    .onAppear { if startsLink { link.controlsIPad = true } }
    .onDisappear { if startsLink { link.controlsIPad = false } }
    .onReceive(link.$iPadState) { state in
      guard let (id, fingerprint) = pendingSend, let state, state.scripts.contains(where: { $0.macID == id && $0.id == state.presenting && $0.fingerprint == fingerprint }) else { return }
      var sent = UserDefaults.standard.dictionary(forKey: "padRelaySentFingerprints") as? [String: String] ?? [:]
      sent[id.uuidString] = fingerprint
      UserDefaults.standard.set(sent, forKey: "padRelaySentFingerprints")
      pendingSend = nil
    }
  }

  /// The iPad's exposure settings for the Adjust panels: a change goes out as only the fields that changed.
  /// Edits made before the iPad's next report (sent at most every 200 ms) build on each other, not on the old report.
  private var remoteGuides: Binding<CameraGuides> {
    func shown() -> CameraGuides {
      if let pending = pendingGuides, Date().timeIntervalSince(pending.at) < 0.75 { return pending.guides }
      return ExposureMenuLogic.guides(from: currentState?.guides ?? .init())
    }
    return Binding(get: shown, set: { new in
      let update = ExposureMenuLogic.update(from: shown(), to: new)
      guard update != PadRemote.Guides() else { return }
      pendingGuides = (new, Date())
      link.send(.cameraGuides(update))
    })
  }

  private func leaveClean() {
    link.send(.look(.init(focusMode: false)))
    link.setCleanScreen(false)
  }

  private func setupBar(_ state: PadRemote.State) -> some View {
    PresenterSetupBar(scale: store.uiZoom) {
      deviceMenu(state)
      Button {
        link.send(.look(.init(presenterSetup: false)))
        link.send(state.running || (state.countdownRemaining ?? 0) > 0 ? .pause : .play)
      } label: { BarLabel(title: state.running || (state.countdownRemaining ?? 0) > 0 ? "Pause" : "Start reading", symbol: state.running || (state.countdownRemaining ?? 0) > 0 ? "pause.fill" : "play.fill").frame(minWidth: 144) }
        .buttonStyle(BarButtonStyle(role: .prominent)).keyboardShortcut(.space, modifiers: [])
        .accessibilityLabel((state.countdownRemaining ?? 0) > 0 ? "Pause, cancel countdown" : state.running ? "Pause" : "Start reading")
        .help((state.countdownRemaining ?? 0) > 0 ? "Pause and cancel countdown (Space)" : state.running ? "Pause (Space)" : "Start reading (Space)")
        .disabled(!state.running && (state.countdownRemaining ?? 0) == 0 && (state.presenting == nil || state.cameraOnly == true || state.editing == true))
      Button { link.send(.backToStart) } label: { BarLabel(title: "Back", symbol: "arrow.counterclockwise") }
        .buttonStyle(BarButtonStyle(role: .secondary)).keyboardShortcut(.home, modifiers: [])
      Text("\((state.countdownRemaining ?? 0) > 0 ? "Starting in \(state.countdownRemaining ?? 0)" : state.running ? "Reading" : "Paused") · word \(state.word) of \(state.words)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
    } devices: {
      BarGroup(label: "Camera, microphone and script") {
        BarDeviceControl(offIsWarning: false, title: "Camera", offTitle: "Camera off", onSymbol: "video.fill", offSymbol: "video.slash.fill",
          isOn: state.cameraUsesMac == false ? state.localCameraOn ?? false : state.macStatus?.cameraOn ?? link.cameraOn,
          toggleHelp: "Turn camera on or off", menuLabel: "Choose camera", menuValue: state.localCameraID ?? state.macStatus?.selectedCamera ?? "Default",
          toggle: { link.send(.cameraOn(!(state.cameraUsesMac == false ? state.localCameraOn ?? false : state.macStatus?.cameraOn ?? link.cameraOn))) }) { cameraMenu(state) }
        BarDivider()
        micControl(state)
        PresenterLinkedLevel(meter: state.voiceSource == "iPad" ? link.iPadMicMeter : link.micMeter)
        BarDivider()
        BarToggle(title: "Script", symbol: "text.alignleft", isOn: state.look?.scriptVisible ?? true) {
          link.send(.look(.init(scriptVisible: !(state.look?.scriptVisible ?? true))))
        }.disabled(state.cameraOnly == true)
      }
    } tools: {
      BarGroup(label: "Picture tools", raised: false) {
        BarToggle(title: "Zebras", symbol: "rectangle.pattern.checkered", isOn: state.guides?.zebras ?? false,
          help: "Zebra stripes on the iPad's picture. Right-click for choices.") {
          link.send(.cameraGuides(.init(zebras: !(state.guides?.zebras ?? false))))
        }.contextMenu {
          ZebraMenuContent(guides: state.guides ?? .init(), title: state.deviceName, enabled: link.iPadState != nil || stateOverride != nil,
            send: { link.send(.cameraGuides($0)) }, adjust: { zebraAdjustOpen = true })
        }.popover(isPresented: $zebraAdjustOpen) {
          ScrollView { ZebraAdjustView(guides: remoteGuides).padding(Space.lg) }.frame(width: 460, height: 560).uiZoom(store.uiZoom)
        }
        BarToggle(title: "False colour", symbol: "circle.lefthalf.filled", isOn: state.guides?.falseColour ?? false,
          help: "False colour on the iPad's picture. Right-click for choices.") {
          link.send(.cameraGuides(.init(falseColour: !(state.guides?.falseColour ?? false))))
        }.contextMenu {
          FalseColourMenuContent(guides: state.guides ?? .init(), title: state.deviceName, enabled: link.iPadState != nil || stateOverride != nil,
            send: { link.send(.cameraGuides($0)) }, adjust: { colourAdjustOpen = true })
        }.popover(isPresented: $colourAdjustOpen) {
          ScrollView { FalseColourAdjustView(guides: remoteGuides).padding(Space.lg) }.frame(width: 460, height: 560).uiZoom(store.uiZoom)
        }
        BarToggle(title: "Guides", symbol: "squareshape.split.3x3", isOn: state.guides?.thirds == true || state.guides?.centre == true) {
          let on = state.guides?.thirds != true && state.guides?.centre != true
          link.send(.cameraGuides(.init(thirds: on, centre: false)))
        }.contextMenu { guidesMenu(state.guides ?? .init()) }
      }
    } options: {
      PresenterTurnControls(mirror: Binding(get: { state.look?.horizontalMirror ?? false }, set: link.setMirror),
        flip: Binding(get: { state.look?.verticalMirror ?? false }, set: link.setFlip))
      textButton(state)
      BarToggle(title: "Key", symbol: "list.bullet.rectangle", isOn: state.guides?.exposureKey ?? true) {
        link.send(.cameraGuides(.init(exposureKey: !(state.guides?.exposureKey ?? true))))
      }
      PresenterCleanMenu(selected: cleanLook, active: state.activeCleanLook != nil,
        keepMicMeter: Binding(get: { state.look?.keepMicMeter ?? true }, set: { link.send(.look(.init(keepMicMeter: $0))) }),
        choose: { look in
          link.send(.look(.init(focusMode: look == .scriptOnly, cleanLook: look)))
          link.setCleanScreen(!(state.activeCleanLook != nil && cleanLook == look))
        }, leave: { leaveClean() })
    }
    .padding(.horizontal, Space.md).background(PresenterBar.background)
  }
  private func micControl(_ state: PadRemote.State) -> some View {
    BarDeviceControl(title: "Mic", onSymbol: "mic.fill", offSymbol: "mic.slash.fill", isOn: state.micOn ?? true,
      toggleHelp: "Turn microphone on or off", menuLabel: "Choose microphone", menuValue: state.selectedMicrophone ?? "Default",
      toggle: { link.setMicOn(!(state.micOn ?? true)) }) { voiceMenu(state) }
  }
  private func textButton(_ state: PadRemote.State) -> some View {
    Button { textOpen.toggle() } label: { BarLabel(title: "Text", symbol: "textformat.size") }
      .buttonStyle(BarButtonStyle())
      .popover(isPresented: $textOpen) { ScrollView { adjustControls(state).padding(Space.lg) }.frame(width: 460, height: 560).uiZoom(store.uiZoom) }
  }
  private var liveCamera: some View {
    Group {
      if currentState?.pictureMode == .off && currentState?.cameraOnly != true {
        Color.black
      } else if let id = currentState?.localCameraID {
        Color.black.overlay {
          Label(currentState?.localCameras?.first(where: { $0.id == id })?.name ?? "Camera on iPad", systemImage: "ipad")
            .foregroundStyle(.secondary)
        }
      } else if let image = previewOverride {
        Image(decorative: image, scale: 1).resizable().scaledToFit()
          .overlay {
            GeometryReader { geometry in
              let guides = currentState.map { Self.replicaGuides($0) } ?? CameraGuides()
              let picture = guides.rotation.fittedRect(aspect: CGSize(width: image.width, height: image.height), in: CGRect(origin: .zero, size: geometry.size))
              Path(CameraOverlay.guidePath(picture: picture, guides: guides)).stroke(Color(cgColor: guides.strokeColor), lineWidth: 1)
            }
          }
      } else if startsLink && link.cameraOn {
        CameraPreview(model: CameraModel.shared, presenter: true,
          guidesOverride: currentState.map { Self.replicaGuides($0, base: CameraModel.shared.guides) })
      } else {
        Color.black.overlay { Label("Camera off", systemImage: "video.slash").foregroundStyle(.secondary) }
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
  }
  private func status(_ state: PadRemote.State) -> some View {
    HStack { Text(state.deviceName ?? "iPad").font(.headline); Spacer(); scriptMenu(state) }
  }
  private func deviceChoices(_ state: PadRemote.State) -> some View {
    VStack(alignment: .leading, spacing: Space.md) {
      Text("iPads").font(.headline)
      ForEach(devicesOverride ?? link.pairingDevices) { device in
        HStack {
          Button { devicesOpen = false; link.requestPairing(device) } label: {
            Label(link.displayName(for: device), systemImage: "ipad")
          }
          Spacer()
          if link.pairingCode(id: device.id, name: device.name) != nil {
            Button("Forget") { link.forgetIPad(id: device.id) }
          }
        }
      }
      Divider()
      HStack {
        Button("Rename…") { devicesOpen = false; newName = state.deviceName ?? "iPad"; renaming = true }
        Spacer()
        Button("Disconnect") { devicesOpen = false; link.disconnect() }
      }
    }.frame(minWidth: 320)
  }
  private func deviceMenu(_ state: PadRemote.State) -> some View {
    Button { if startsLink { link.usesWiFi = true }; devicesOpen.toggle() } label: {
      HStack { Label(state.deviceName ?? "iPad", systemImage: "ipad"); Image(systemName: "chevron.down") }
    }.fixedSize()
      .popover(isPresented: $devicesOpen) { deviceChoices(state).padding(Space.lg).uiZoom(store.uiZoom) }
  }
  private func cameraMenu(_ state: PadRemote.State) -> some View {
    Group {
      Section {
        ForEach(state.macStatus?.cameras ?? link.cameraSources) { source in
          deviceChoice(source.name, onIPad: false, selected: state.cameraUsesMac != false && state.macStatus?.selectedCamera == source.id) {
            link.chooseCamera(source.id, onIPad: false)
          }
        }
      } header: { Label("On this Mac", systemImage: "laptopcomputer") }
      Divider()
      Section {
        ForEach(state.localCameras ?? []) { source in
          deviceChoice(source.name, onIPad: true, selected: state.localCameraID == source.id) { link.chooseCamera(source.id, onIPad: true) }
        }
        if state.localCameras == nil { Text("Update the iPad app to list its cameras") }
      } header: { Label("On " + (state.deviceName ?? "iPad"), systemImage: "ipad") }
      Divider()
      CameraRotationMenu(angle: state.cameraUsesMac != false ? link.macStatus.cameraRotation ?? CameraModel.shared.guides.rotation.rawValue : state.guides?.rotation ?? 0) {
        link.setCameraRotation($0)
      }
      Picker("Picture", selection: Binding(get: { state.pictureMode ?? .off }, set: link.setPictureMode)) {
        Text("Off").tag(PadRemote.PictureMode.off)
        Text("Behind the script").tag(PadRemote.PictureMode.behindScript)
        Text("Monitor only").tag(PadRemote.PictureMode.monitorOnly)
      }
      lookSlider("Dim picture", value: state.look?.videoDimming ?? 0.5, range: 0...1, percentage: true) { link.send(.look(.init(videoDimming: $0))) }
      Picker("Quality", selection: Binding(get: { state.picturePriority ?? .realTime720p }, set: link.setPicturePriority)) {
        Text("Real time 720p").tag(PadRemote.PicturePriority.realTime720p)
        Text("Sharper 1080p").tag(PadRemote.PicturePriority.sharper1080p)
      }
    }
  }
  /// A menu row with the device's Mac or iPad icon and the native tick on the one that is live.
  private func deviceChoice(_ name: String, onIPad: Bool, selected: Bool, choose: @escaping () -> Void) -> some View {
    Toggle(isOn: Binding(get: { selected }, set: { if $0 { choose() } })) {
      Label(name, systemImage: onIPad ? "ipad" : "laptopcomputer")
    }
  }
  private func voiceMenu(_ state: PadRemote.State) -> some View {
    Group {
      Section {
        ForEach(state.macStatus?.microphones ?? link.macStatus.microphones ?? []) { source in
          deviceChoice(source.name, onIPad: false, selected: state.voiceSource == "Mac" && state.selectedMicrophone == source.id) {
            link.chooseMicrophone(source.id, onIPad: false)
          }
        }
      } header: { Label("On this Mac", systemImage: "laptopcomputer") }
      macChannelPicker(state)
      Divider()
      Section {
        if let microphones = state.localMicrophones, !microphones.isEmpty {
          ForEach(microphones) { source in
            deviceChoice(source.name, onIPad: true, selected: state.voiceSource == "iPad" && state.selectedMicrophone == source.id) {
              link.chooseMicrophone(source.id, onIPad: true)
            }
          }
        } else {
          deviceChoice("iPad microphone", onIPad: true, selected: state.voiceSource == "iPad") { link.chooseMicrophone("", onIPad: true) }
        }
      } header: { Label("On " + (state.deviceName ?? "iPad"), systemImage: "ipad") }
    }
  }
  static let guideColours = [("Blue", "#3F8CFF"), ("White", "#FFFFFF"), ("Yellow", "#FFD60A"), ("Red", "#FF453A"), ("Green", "#30D158")]
  /// The Guides right-click menu. Colour, strength and darkening need an iPad that reports them (iPad 3.1 on);
  /// an older iPad would ignore them, so they are left out rather than shown doing nothing.
  @ViewBuilder func guidesMenu(_ guides: PadRemote.Guides) -> some View {
    let send = { link.send(.cameraGuides($0)) }
    Toggle("Thirds", isOn: Binding(get: { guides.thirds ?? false }, set: { send(.init(thirds: $0)) }))
    if guides.guideColour == nil {
      Toggle("Centre", isOn: Binding(get: { guides.centre ?? false }, set: { send(.init(centre: $0)) }))
    } else {
      Picker("Centre", selection: Binding(get: { guides.centreDot == true ? "Dot" : guides.centre == true ? "Cross" : "Off" }, set: {
        send(.init(centre: $0 == "Cross", centreDot: $0 == "Dot"))
      })) { ForEach(["Off", "Cross", "Dot"], id: \.self) { Text($0).tag($0) } }
    }
    Picker("Frame marker", selection: Binding(get: { guides.marker ?? "Off" }, set: { send(.init(marker: $0)) })) {
      Text("Off").tag("Off")
      ForEach(CameraAspect.presets) { Text($0.label).tag($0.label) }
    }
    if let colour = guides.guideColour {
      // A value set on the iPad's own Settings that is not a step here stays listed (as Custom for a colour).
      let current = colour.uppercased(), strength = guides.guideStrength ?? 85, shade = guides.shade ?? 50
      Picker("Guide colour", selection: Binding(get: { current }, set: { send(.init(guideColour: $0)) })) {
        ForEach(Self.guideColours + (Self.guideColours.contains { $0.1 == current } ? [] : [("Custom", current)]), id: \.1) { Text($0.0).tag($0.1) }
      }
      Picker("Guide strength", selection: Binding(get: { strength }, set: { send(.init(guideStrength: $0)) })) {
        ForEach(Array(Set([25, 50, 75, 85, 100, strength])).sorted(), id: \.self) { Text("\($0)%").tag($0) }
      }
      Picker("Darken outside frame", selection: Binding(get: { shade }, set: { send(.init(shade: $0)) })) {
        ForEach(Array(Set([0, 25, 50, 75, shade])).sorted(), id: \.self) { Text($0 == 0 ? "Off" : "\($0)%").tag($0) }
      }
    }
  }
  /// Left, Right or Both for the Mac mic voice follow hears, shown only for a mic with more than one channel, as in
  /// the Mac presenter's Mic menu.
  @ViewBuilder private func macChannelPicker(_ state: PadRemote.State) -> some View {
    // The Mac's own status first: the copy relayed back through the iPad lags a report behind.
    let mac = link.macStatus.microphones == nil ? state.macStatus ?? link.macStatus : link.macStatus
    if state.voiceSource == "Mac", let id = state.selectedMicrophone,
      let source = (mac.microphones ?? []).first(where: { $0.id == id }), (source.channels ?? 1) > 1 {
      Picker("Channel", selection: Binding(get: { AudioChannel(rawValue: mac.microphoneChannel ?? "") ?? .both },
        set: { link.setMacMicrophoneChannel($0) })) {
        ForEach(AudioChannel.allCases, id: \.self) { Text($0.rawValue).tag($0) }
      }
    }
    if state.voiceSource == "Mac" {
      // The Settings slider's value stays listed when it is not one of these steps.
      let gain = store.settings.inputGain
      Picker("Microphone volume", selection: Binding(get: { gain }, set: { link.setMacMicrophoneGain($0) })) {
        ForEach(Array(Set([0.5, 0.75, 1, 1.5, 2, 3, 4, gain])).sorted(), id: \.self) { Text("\(Int(($0 * 100).rounded()))%").tag($0) }
      }
    }
  }
  private func scriptMenu(_ state: PadRemote.State, title: String? = nil) -> some View {
    Menu {
      ForEach(state.scripts, id: \.id) { script in Button(script.title) { link.send(.present(script.id)) } }
      if !store.scripts.isEmpty {
        Section("Send from this Mac") {
          ForEach(store.scripts) { script in Button(script.metadata.title) { selectedMac = script.id; sendSelected() } }
        }
      }
      if state.presenting != nil { Divider(); Button("Close script") { link.send(.close) } }
    } label: { Label(title ?? state.scripts.first(where: { $0.id == state.presenting })?.title ?? "No script", systemImage: "doc.text") }
      .disabled(state.editing == true).fixedSize()
  }

  func adjustControls(_ state: PadRemote.State) -> some View {
    VStack(alignment: .leading, spacing: Space.md) {
      PresenterTextPanel(
        mode: Binding(get: { state.mode }, set: { setVoice($0 == "Voice" ? (state.voiceSource == "Mac" ? "mac" : "ipad") : "off", state) }),
        countdown: Binding(get: { state.startDelay ?? 3 }, set: { link.send(.startDelay($0)) }),
        fontName: Binding(get: { state.look?.fontName ?? "Lexend Deca" }, set: { link.send(.look(.init(fontName: $0))) }),
        fontSize: Binding(get: { state.look?.fontSize ?? 44 }, set: { link.send(.look(.init(fontSize: $0))) }),
        textWidth: Binding(get: { state.look?.textWidth ?? 1 }, set: { link.send(.look(.init(textWidth: $0))) }),
        lineSpacing: Binding(get: { state.look?.lineSpacing ?? 0.16 }, set: { link.send(.look(.init(lineSpacing: $0))) }),
        paragraphSpacing: Binding(get: { state.look?.paragraphSpacing ?? 0.34 }, set: { link.send(.look(.init(paragraphSpacing: $0))) }),
        guideFraction: Binding(get: { state.look?.guideFraction ?? 0.35 }, set: { link.send(.look(.init(guideFraction: $0))) }),
        bandOpacity: Binding(get: { state.look?.readingBandOpacity ?? 0.12 }, set: { link.send(.look(.init(readingBandOpacity: $0))) }),
        fonts: AvailableFonts.presenter,
        readingExtras: AnyView(Group {
          if state.mode != "Voice" {
            Stepper("\(state.speed) wpm", value: Binding(get: { state.speed }, set: { link.send(.speed($0)) }), in: 20...300, step: 10)
          }
        }),
        fontWeight: Binding(get: { state.look?.fontWeight ?? "Regular" }, set: { link.send(.look(.init(fontWeight: $0))) }),
        alignment: Binding(get: { state.look?.alignment ?? "Left" }, set: { link.send(.look(.init(alignment: $0))) }),
        textColour: Binding(get: { state.look?.textColorHex ?? "#FFFFFF" }, set: { link.send(.look(.init(textColorHex: $0))) }),
        stageDirections: Binding(get: { state.look?.showCues ?? false }, set: { link.send(.look(.init(showCues: $0))) }))
      if let presets = state.presets, !presets.isEmpty {
        Menu("Reading presets") { ForEach(presets, id: \.self) { name in Button(name) { link.send(.preset(name)) } } }
      }
    }
  }
  private func sendSelected() {
    guard let record = store.scripts.first(where: { $0.id == selectedMac }), record.markdown.utf8.count <= PadRemote.Transfer.maximumMarkdownBytes, record.metadata.title.count <= PadRemote.Transfer.maximumTitleLength else { return }
    let sent = UserDefaults.standard.dictionary(forKey: "padRelaySentFingerprints") as? [String: String] ?? [:]
    pendingSend = (record.id, MarkdownLibrary.fingerprint(record.markdown))
    link.send(.sendScript(.init(macID: record.id, title: record.metadata.title, markdown: record.markdown, basis: sent[record.id.uuidString], present: true)))
  }
  private func setVoice(_ value: String, _ state: PadRemote.State) {
    if value == "mac" {
      link.send(.selectMicrophone(store.settings.audioDeviceUID ?? "", onIPad: false))
      message = nil
      if state.markdown != nil { link.relay.startFromIPad(settings: store.settings) }
      else if let id = state.scripts.first(where: { $0.id == state.presenting })?.macID,
        let record = store.scripts.first(where: { $0.id == id }) {
        link.relay.start(script: record, settings: store.settings)
      } else { message = "Send the script from this Mac first" }
    } else {
      if link.relay.isRelaying { link.relay.stop() }
      if value == "ipad" { link.setVoiceSource("iPad"); link.send(.mode("Voice")) }
      else { link.send(.mode("Manual")) }
    }
  }
  private func lookSlider(_ title: String, value: Double, range: ClosedRange<Double>, percentage: Bool = false, set: @escaping (Double) -> Void) -> some View {
    HStack { Text(title).frame(width: 120, alignment: .leading); Slider(value: Binding(get: { value }, set: set), in: range); Text(percentage ? "\(Int(value * 100))%" : value.formatted(.number.precision(.fractionLength(0...2)))).frame(width: 56) }
  }
}

private struct RelayNotice: View {
  @ObservedObject var relay: PadVoiceRelay
  var body: some View {
    if !relay.isRelaying, !["Off", "Stopped"].contains(relay.status) { Text(relay.status).foregroundStyle(.orange) }
  }
}

struct IPadButton: View {
  @ObservedObject var link = IPadCameraSender.shared
  @Environment(\.openWindow) private var openWindow
  var body: some View {
    Button { openWindow(id: "ipad-remote") } label: {
      HStack(spacing: Space.sm) {
        Label("iPad Control", systemImage: "ipad")
        if link.iPadState != nil { Circle().fill(.green).frame(width: Space.sm, height: Space.sm) }
      }
    }.help("Open iPad Control (⌥⌘I)").accessibilityValue(link.iPadState == nil ? "Not connected" : "Connected")
  }
}
#endif

#if os(macOS)
/// Opt the console into AppKit's standard green-button, View menu and Globe-F actions.
struct IPadWindowConfigurator: NSViewRepresentable {
  @MainActor static weak var window: NSWindow?
  /// View > Full screen acts on iPad Control while it is in front; otherwise it stays the presenter's.
  @MainActor static func fullScreenTarget(key: NSWindow?) -> NSWindow? {
    guard let key, key === window else { return nil }
    return key
  }
  static func configure(_ window: NSWindow) {
    Self.window = window
    window.collectionBehavior.remove([.fullScreenAuxiliary, .fullScreenNone])
    window.collectionBehavior.insert(.fullScreenPrimary)
    window.styleMask.remove(.nonactivatingPanel)
    window.styleMask.formUnion([.titled, .closable, .miniaturizable, .resizable])
    window.level = .normal
    if let button = window.standardWindowButton(.zoomButton) {
      button.target = window
      button.action = #selector(NSWindow.toggleFullScreen(_:))
    }
  }
  final class Anchor: NSView {
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let window { IPadWindowConfigurator.configure(window) }
    }
  }
  func makeNSView(context: Context) -> NSView { Anchor() }
  func updateNSView(_ view: NSView, context: Context) {
    if let window = view.window { Self.configure(window) }
  }
}
#endif
