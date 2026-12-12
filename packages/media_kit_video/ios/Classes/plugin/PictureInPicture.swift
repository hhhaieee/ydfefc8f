import AVKit
import Flutter
import UIKit

@available(iOS 15.0, *)
final class PictureInPicture: NSObject, AVPictureInPictureControllerDelegate,
    AVPictureInPictureSampleBufferPlaybackDelegate {
  private let channel: FlutterMethodChannel
  private let layer = AVSampleBufferDisplayLayer()
  private lazy var controller = AVPictureInPictureController(contentSource: .init(
    sampleBufferDisplayLayer: layer,
    playbackDelegate: self
  ))
  private var pool: CVPixelBufferPool?
  private var dimensions: CGSize = .zero
  private(set) var selectedHandle: Int64?
  private var playing = false
  private var starting = false
  private var hasFrame = false
  private var possibleObservation: NSKeyValueObservation?

  // 点播时间轴：仅用于让系统识别为点播、显示快进/快退按钮并支持相对跳转。
  // 注意：送帧 PTS 仍走基座原来的 host 时钟 + DisplayImmediately，绝不改成
  // 跟随 mpv 位置插值——那套机制（79 的做法）会引入 seek 时的 PTS 跳变与
  // Dart→Swift 高频位置回传，是画中画返回卡死的主因，这里坚决不碰。
  private var mediaDuration: Double = 0
  private var mediaPosition: Double = 0
  // 用户点「返回全屏」后，本次会话内抑制自动画中画重进：掐断「返回→视图
  // 重建→系统又自动重进→flush layer→视频输出被拖死」的死循环。换集
  // (handle 变化)视为新会话，重新允许；手动点画中画按钮不受影响。
  private var autoEnterSuppressed = false
  // Dart 传来的纯偏好（是否选了「自动画中画」），与抑制标志分开记：
  // 解除「返回全屏」抑制时靠它把系统自动进入开关恢复到正确值。
  private var autoEnterPreference = false
  // 原生记住的「是否允许自动画中画」。App 进后台时据此摘掉视频源 layer，
  // 让系统没有可自动拉起画中画的渲染源；不依赖 Dart 侧的生命周期时序。
  private var autoEnterAllowed = false
  private var appInBackground = false
  // Dart 侧「外部播放会话」抑制：打开播放器选择页 / 跳外部播放器 / 用浏览器
  // 打开期间置 true。仅关 canStartPictureInPictureAutomaticallyFromInline 挡不住
  // 系统凭「正在渲染的视频层 + 后台音频」自动拉起画中画；这里在抑制期间物理
  // 摘掉画中画专用 layer 并阻止重新挂载，系统没有可呈现的源就无法自动进入。
  // 该 layer 只是画中画源，不影响 Flutter 正常播放画面；手动画中画按钮不受影响。
  private var externalSessionSuppress = false
  // 「返回全屏」抑制的解除任务：视图重建完成后提前把自动进入开关恢复成 true，
  // 使 canStartPictureInPictureAutomaticallyFromInline 在用户下次离开前就位。
  private var suppressResetWork: DispatchWorkItem?

  var possible: Bool { selectedHandle != nil && hasFrame && controller.isPictureInPicturePossible }

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
    layer.videoGravity = .resizeAspect
    controller.delegate = self
    // 关闭线性播放，系统才会显示快进/快退按钮（skipByInterval 才有意义）。
    controller.requiresLinearPlayback = false
    possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.new]) {
      [weak self] _, _ in
      DispatchQueue.main.async { self?.publishAvailability() }
    }
    // 进后台/回前台由原生直接感知，不依赖 Dart 生命周期回调的时序。
    // 用 willResignActive（inactive 阶段）而非 didEnterBackground，早于系统
    // 决定自动拉起画中画的时机，确保摘除视频源生效。
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(appWillResignActive),
      name: UIApplication.willResignActiveNotification,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(appDidBecomeActive),
      name: UIApplication.didBecomeActiveNotification,
      object: nil
    )
    // 其他 App 抢占音频打断画中画时，原生直接感知中断：一方面把按钮刷成
    // 「播放」，另一方面下发明确 pause 让 Dart 真正暂停 mpv，避免停留在
    // 「state.playing=true 但音频已停」的假播放态。见 audioSessionInterrupted。
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(audioSessionInterrupted(_:)),
      name: AVAudioSession.interruptionNotification,
      object: nil
    )
  }

  deinit {
    suppressResetWork?.cancel()
    NotificationCenter.default.removeObserver(self)
  }

  /// 解除「返回全屏」留下的自动进入抑制，并把系统开关恢复到当前偏好。
  /// 只在自动画中画偏好下才会真正放行；后台播放/离开即暂停保持关闭。
  private func clearAutoEnterSuppression() {
    suppressResetWork?.cancel()
    suppressResetWork = nil
    guard autoEnterSuppressed else { return }
    autoEnterSuppressed = false
    autoEnterAllowed = autoEnterPreference
    controller.canStartPictureInPictureAutomaticallyFromInline = autoEnterAllowed
  }

  /// 即将失去激活（上滑 Home、锁屏、切多任务）：若当前不允许自动画中画，
  /// 把视频源 layer 从 window 摘掉。系统（iOS 15+）会对「正在渲染的视频层 +
  /// 后台音频」自动拉起画中画，仅靠 canStartPictureInPictureAutomaticallyFromInline
  /// =false 挡不住；移除 layer 后系统没有可呈现的源，物理上无法自动进入画中画。
  /// 这个 layer 只是画中画视频源，不影响 Flutter 正常播放画面；音频后台播放也
  /// 不走它，故均不受影响。已经手动进入画中画时不摘，避免中断用户主动的画中画。
  @objc private func appWillResignActive() {
    appInBackground = true
    // 外部播放会话（跳外部播放器/浏览器）抑制期间：绝不能解除自动进入开关。
    // 过去这里无条件 clearAutoEnterSuppression()，会把外部会话抑制期间刚关掉的
    // canStartPictureInPictureAutomaticallyFromInline 又打开，系统随即在退后台时
    // 拉起画中画，用户从外部 App 回来还得手动关。外部会话期间保持关闭并摘层。
    if externalSessionSuppress {
      controller.canStartPictureInPictureAutomaticallyFromInline = false
      if selectedHandle != nil, !controller.isPictureInPictureActive {
        layer.removeFromSuperlayer()
      }
      return
    }
    // 用户主动离开（上滑 Home / 锁屏）：若偏好是自动画中画，解除上一步
    // 「返回全屏」留下的自动进入抑制。抑制只在返回那一刻短暂有效，用于掐断
    // 视图重建时的死循环；到了下一次真正离开时应当放行，否则残留到下一次
    // 上滑就会出现「时灵时不灵」（返回全屏后进不去画中画）。
    clearAutoEnterSuppression()
    guard !autoEnterAllowed, selectedHandle != nil,
          !controller.isPictureInPictureActive else { return }
    layer.removeFromSuperlayer()
  }

  /// 回到前台：恢复视频层挂载，画面正常显示。
  @objc private func appDidBecomeActive() {
    appInBackground = false
    guard selectedHandle != nil, layer.superlayer == nil else { return }
    attachLayer()
  }

  /// 其他 App 抢占音频打断画中画：只刷图标不够——那会让 mpv 停在「假播放态」
  /// （state.playing 仍为 true，但音频输出已被系统停掉），用户点播放时幂等
  /// play() 不会重建音频链路，才需要 pause→seek→play 那套 hack 补救。
  /// 根治：打断时下发明确 pause 让 Dart 真正暂停 mpv，使底层状态与图标一致；
  /// 用户点播放时 setPlaying(true) 会先 setActive(true) 抢回被 deactivate 的
  /// 音频会话，再一次 play() 即可真正出声。
  /// 不在此处 deactivate 音频会话——会话的解绑/恢复由 AppDelegate 统一处理，
  /// AppDelegate 那套中断处理被 targets 门控（仅后台播放开启时生效），画中画
  /// 场景不一定覆盖，所以这里补一条画中画专用的 pause，两条链路都收敛到暂停，
  /// 幂等不冲突。
  @objc private func audioSessionInterrupted(_ note: Notification) {
    guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
          let type = AVAudioSession.InterruptionType(rawValue: raw),
          type == .began else { return }
    guard selectedHandle != nil, playing else { return }
    playing = false
    controller.invalidatePlaybackState()
    channel.invokeMethod("pictureInPictureAction", arguments: ["action": "pause"])
  }

  func update(
    handle: Int64?, playing: Bool, autoEnter: Bool, duration: Double, position: Double,
    suppress: Bool = false
  ) {
    // 记录外部播放会话抑制状态（打开播放器选择页 / 跳外部 / 用浏览器打开期间为 true）。
    externalSessionSuppress = suppress
    if self.selectedHandle != handle {
      if self.selectedHandle == nil, handle != nil {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
      }
      self.selectedHandle = handle
      hasFrame = false
      // 时间轴仅用于 timeRange；换集时重置到新片子的起点。
      mediaPosition = position.isFinite && position >= 0 ? position : 0
      layer.flushAndRemoveImage()
      controller.invalidatePlaybackState()
      publishAvailability()
      // 换集/新片源视为新会话，重新允许自动画中画。
      autoEnterSuppressed = false
    }
    // 时长与真实位置用于点播 timeRange；只在明显变化时刷新，避免频繁失效。
    if duration.isFinite && duration > 0, abs(duration - mediaDuration) > 0.5 {
      mediaDuration = duration
      controller.invalidatePlaybackState()
    }
    if position.isFinite && position >= 0, abs(position - mediaPosition) > 0.5 {
      mediaPosition = position
      controller.invalidatePlaybackState()
    }
    if handle == nil {
      autoEnterAllowed = false
      controller.canStartPictureInPictureAutomaticallyFromInline = false
      if controller.isPictureInPictureActive {
        controller.stopPictureInPicture()
      } else if !starting {
        layer.removeFromSuperlayer()
      }
      return
    }
    // 记住用户偏好（纯值）与当前是否允许自动进入：后台播放/离开即暂停时
    // autoEnter=false；返回全屏的抑制只短暂保留，解除后据此恢复系统开关。
    autoEnterPreference = autoEnter
    autoEnterAllowed = autoEnter && !autoEnterSuppressed
    // 用户点过「返回全屏」后抑制自动重进，掐断返回卡死的死循环；
    // 该抑制在用户下一次主动离开时由 appWillResignActive 解除。
    // 外部播放会话抑制期间强制关闭自动进入开关。
    controller.canStartPictureInPictureAutomaticallyFromInline =
      autoEnterAllowed && !externalSessionSuppress
    if self.playing != playing {
      self.playing = playing
      controller.invalidatePlaybackState()
    }
    // 外部播放会话期间物理摘掉画中画视频源：系统没有可呈现的 layer，
    // 即使视频正在播放 + 后台音频，也无法自动拉起画中画（仅靠开关挡不住）。
    // 会话结束（suppress=false）后恢复挂载，手动画中画按钮不受影响。
    if externalSessionSuppress {
      layer.removeFromSuperlayer()
    } else {
      attachLayer()
    }
  }

  /// 后台播放 / 离开即暂停时，进后台后不再挂载视频源 layer，
  /// 防止 position 变化触发 update()/enqueue() 时又把 layer 挂回去而前功尽弃。
  /// 外部播放会话抑制期间同样 withholding，防止播放中的帧经 enqueue 把 layer
  /// 重新挂回而让自动画中画有机可乘。
  /// 手动点画中画按钮走 start()，那时 layer 已挂载（前台），不受此限。
  private var shouldWithholdLayer: Bool {
    (externalSessionSuppress || (appInBackground && !autoEnterAllowed)) &&
      !controller.isPictureInPictureActive
  }

  private func attachLayer() {
    if shouldWithholdLayer { return }
    guard let window = UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene })
      .flatMap({ $0.windows })
      .first(where: { $0.isKeyWindow }),
      let root = window.rootViewController?.view,
      let parent = root.layer.superlayer else { return }
    if layer.superlayer !== parent {
      parent.insertSublayer(layer, below: root.layer)
    }
    layer.frame = root.layer.frame
  }

  func start() -> Bool {
    guard possible else { return false }
    starting = true
    controller.startPictureInPicture()
    return true
  }

  func stop() {
    if controller.isPictureInPictureActive { controller.stopPictureInPicture() }
  }

  private func publishAvailability() {
    channel.invokeMethod("pictureInPicturePossible", arguments: possible)
  }

  func needsFrame(handle: Int64) -> Bool {
    self.selectedHandle == handle && (!hasFrame || starting || controller.isPictureInPictureActive)
  }

  func enqueue(
    _ source: CVPixelBuffer, handle: Int64, refresh: Bool = false, decodedFrame: Bool = false
  ) {
    guard self.selectedHandle == handle, refresh || needsFrame(handle: handle) else { return }
    if layer.superlayer == nil { attachLayer() }
    if layer.status == .failed { layer.flush() }
    guard layer.isReadyForMoreMediaData,
          let buffer = decodedFrame ? source : copyFrame(source) else { return }
    if !decodedFrame {
      CVBufferSetAttachment(buffer, kCVImageBufferAlphaChannelIsOpaque, kCFBooleanTrue, .shouldPropagate)
    }
    var format: CMVideoFormatDescription?
    guard CMVideoFormatDescriptionCreateForImageBuffer(
      allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &format
    ) == noErr, let format else { return }
    var timing = CMSampleTimingInfo(
      duration: .invalid,
      presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
      decodeTimeStamp: .invalid
    )
    var sample: CMSampleBuffer?
    guard CMSampleBufferCreateReadyWithImageBuffer(
      allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescription: format,
      sampleTiming: &timing, sampleBufferOut: &sample
    ) == noErr, let sample else { return }
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
       let entry = CFArrayGetValueAtIndex(attachments, 0) {
      let dictionary = unsafeBitCast(entry, to: CFMutableDictionary.self)
      CFDictionarySetValue(
        dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
        Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
      )
    }
    layer.enqueue(sample)
    if !hasFrame {
      hasFrame = true
      controller.invalidatePlaybackState()
      publishAvailability()
    }
  }

  // AVKit may retain a sample after mpv has recycled its render buffer.
  private func copyFrame(_ source: CVPixelBuffer) -> CVPixelBuffer? {
    let width = CVPixelBufferGetWidth(source)
    let height = CVPixelBufferGetHeight(source)
    let size = CGSize(width: width, height: height)
    if dimensions != size {
      dimensions = size
      pool = nil
    }
    if pool == nil {
      let attributes: [String: Any] = [
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:],
      ]
      CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
    }
    guard let pool else { return nil }
    let limits = [kCVPixelBufferPoolAllocationThresholdKey as String: 8] as CFDictionary
    var destination: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
      kCFAllocatorDefault, pool, limits, &destination
    ) == kCVReturnSuccess, let destination else { return nil }
    guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
    guard CVPixelBufferLockBaseAddress(destination, []) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(destination, []) }
    guard let from = CVPixelBufferGetBaseAddress(source),
          let to = CVPixelBufferGetBaseAddress(destination) else { return nil }
    let sourceStride = CVPixelBufferGetBytesPerRow(source)
    let targetStride = CVPixelBufferGetBytesPerRow(destination)
    for row in 0..<height {
      let input = from.advanced(by: row * sourceStride)
      let output = to.advanced(by: row * targetStride)
      memcpy(output, input, width * 4)
    }
    return destination
  }

  func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
    starting = true
    channel.invokeMethod("pictureInPicturePending", arguments: nil)
  }

  func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
    starting = false
    if selectedHandle == nil {
      controller.stopPictureInPicture()
      return
    }
    channel.invokeMethod("pictureInPictureChanged", arguments: ["active": true])
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error
  ) {
    finish()
  }

  func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
    finish()
    // 画中画已停止、返回全屏的视图重建也已完成。延迟一小段再解除抑制：
    // 抑制在返回瞬间仍有效，掐断「视图重建→系统又自动重进」的死循环；
    // 之后提前解除，保证用户下一次上滑 Home 能稳定进入画中画。
    guard autoEnterSuppressed else { return }
    suppressResetWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      self?.clearAutoEnterSuppression()
    }
    suppressResetWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
  }

  private func finish() {
    starting = false
    if selectedHandle == nil { layer.removeFromSuperlayer() }
    channel.invokeMethod("pictureInPictureChanged", arguments: ["active": false])
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping (Bool) -> Void
  ) {
    let restore = selectedHandle != nil
    if restore {
      // 用户明确点「返回全屏」= 要看全屏。立即关掉自动重进，否则返回后
      // 视频视图重建会反复自动重进（曾在一会话内 DidStart 三次），每次
      // flush layer + 重置时间轴，最终拖垮视频输出导致画面卡住。
      autoEnterSuppressed = true
      controller.canStartPictureInPictureAutomaticallyFromInline = false
      // 画中画点「返回全屏」：通知 Dart 解除播放器应用内锁屏（非系统锁屏）。
      channel.invokeMethod("pictureInPictureAction", arguments: ["action": "restore"])
    }
    completion(restore)
  }

  func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
    if playing {
      // 画中画点「播放」时重新激活音频会话：被其他 App 的音频打断后系统会
      // deactivate 本会话，此时即便 Dart 的 player.play() 恢复 mpv，音频输出
      // 仍是停的，用户感知为「点了没反应」。主动抢回会话确保这次点按真正出声。
      let session = AVAudioSession.sharedInstance()
      try? session.setCategory(.playback, mode: .moviePlayback)
      try? session.setActive(true)
    }
    // 同步原生播放态并刷新控件：打断时 audioSessionInterrupted 已把它置为
    // false，若不在这里同步，Dart 下一次 update 会发现状态未变而不下发，
    // 图标会卡在旧态。点按后直接对齐，保证图标与真实意图一致。
    if self.playing != playing {
      self.playing = playing
      controller.invalidatePlaybackState()
    }
    channel.invokeMethod("pictureInPictureAction", arguments: ["action": playing ? "play" : "pause"])
  }

  func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
    !playing
  }

  func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
    // 有限 timeRange 才会被系统判定为点播、显示可用的快进/快退按钮；
    // 无限范围（直播）会让跳转按钮置灰。
    guard hasFrame, mediaDuration.isFinite, mediaDuration > 0 else {
      return .invalid
    }
    // 送帧 timebase 走 host 时钟(CACurrentMediaTime)，故 timeRange 也须以
    // host 时钟为基准构造：start = now - 当前位置，长度 = 时长 + 余量。
    // 这样系统 currentTime 落在区间内，快进(+N)不会越界被判灰。
    let now = CACurrentMediaTime()
    let start = now - mediaPosition
    let span = mediaDuration + 20
    return CMTimeRange(
      start: CMTime(seconds: start, preferredTimescale: 1_000_000),
      duration: CMTime(seconds: span, preferredTimescale: 1_000_000)
    )
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions
  ) {}

  func pictureInPictureController(
    _ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
    completion completionHandler: @escaping () -> Void
  ) {
    // 系统画中画的快进/快退按钮：把秒数转发给 Dart，由 mpv 执行真实 seek。
    // 只做相对跳转转发，不在此重塑送帧时间轴——PTS 仍走 host 时钟，
    // seek 后由真实位置校准 mediaPosition，避免 79 那套插值导致的卡死。
    let seconds = skipInterval.seconds.isFinite ? skipInterval.seconds : 0
    if seconds != 0 {
      // 本地乐观推进 timeRange 基准，让进度与按钮状态即时跟随；随后由真实
      // position 校准。仅更新 timeRange 用的 mediaPosition，绝不触碰送帧 PTS。
      var target = mediaPosition + seconds
      if mediaDuration > 0 {
        target = min(max(0, target), mediaDuration)
      } else {
        target = max(0, target)
      }
      mediaPosition = target
      controller.invalidatePlaybackState()
      channel.invokeMethod("pictureInPictureAction", arguments: [
        "action": "seek",
        "seconds": seconds,
      ])
    }
    completionHandler()
  }
}
