import Flutter
import UIKit
import UniformTypeIdentifiers

final class DocumentAccessPlugin: NSObject, UIDocumentPickerDelegate, FlutterStreamHandler {
  static let channelName = "videoipad/documents"
  static let incomingChannelName = "videoipad/incoming"
  static weak var shared: DocumentAccessPlugin?
  private static var queuedIncomingURL: URL?
  private static let allowedExtensions: Set<String> = ["avi", "mkv", "mp4"]

  private var pendingResult: FlutterResult?
  private var pickerMode: PickerMode = .video
  private var accessedURLs: [URL] = []
  private var currentVideoURL: URL?
  private var currentFolderURL: URL?
  private var pendingIncomingPayload: [String: Any]?
  private var incomingSink: FlutterEventSink?

  private enum PickerMode {
    case video
    case folder
  }

  static func register(messenger: FlutterBinaryMessenger) -> DocumentAccessPlugin {
    let plugin = DocumentAccessPlugin()
    shared = plugin
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler(plugin.handle)
    let incomingChannel = FlutterEventChannel(name: incomingChannelName, binaryMessenger: messenger)
    incomingChannel.setStreamHandler(plugin)
    if let queuedIncomingURL {
      plugin.handleIncoming(queuedIncomingURL)
      Self.queuedIncomingURL = nil
    }
    return plugin
  }

  static func handleIncomingURL(_ url: URL) {
    if let shared {
      shared.handleIncoming(url)
    } else {
      queuedIncomingURL = url
    }
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    incomingSink = events
    if let pendingIncomingPayload {
      events(pendingIncomingPayload)
    }
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    incomingSink = nil
    return nil
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "pickVideo":
      presentVideoPicker(result: result)
    case "takeIncomingVideo":
      let payload = pendingIncomingPayload
      pendingIncomingPayload = nil
      result(payload)
    case "pickFolder":
      let hint = (call.arguments as? [String: Any])?["directoryPath"] as? String
      presentFolderPicker(directoryPath: hint, result: result)
    case "restore":
      restore(arguments: call.arguments as? [String: Any], result: result)
    case "canWriteProgress":
      result(canWriteProgress())
    case "readProgress":
      readProgress(result: result)
    case "writeProgress":
      let contents = (call.arguments as? [String: Any])?["contents"] as? String ?? ""
      writeProgress(contents: contents, result: result)
    case "copyToCache":
      copyToCache(result: result)
    case "release":
      releaseAccess()
      result(nil)
    case "setKeepAwake":
      let enabled = (call.arguments as? [String: Any])?["enabled"] as? Bool ?? false
      UIApplication.shared.isIdleTimerDisabled = enabled
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func presentVideoPicker(result: @escaping FlutterResult) {
    guard pendingResult == nil else {
      result(FlutterError(code: "busy", message: "A file picker is already open.", details: nil))
      return
    }
    pendingResult = result
    pickerMode = .video

    var types: [UTType] = [.mpeg4Movie, .avi, .movie]
    if let mkv = UTType(filenameExtension: "mkv") {
      types.append(mkv)
    }
    if let avi = UTType(filenameExtension: "avi") {
      types.append(avi)
    }
    if let mp4 = UTType(filenameExtension: "mp4") {
      types.append(mp4)
    }

    let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: false)
    picker.delegate = self
    picker.allowsMultipleSelection = false
    picker.shouldShowFileExtensions = true
    present(picker, result: result)
  }

  private func presentFolderPicker(directoryPath: String?, result: @escaping FlutterResult) {
    guard pendingResult == nil else {
      result(FlutterError(code: "busy", message: "A file picker is already open.", details: nil))
      return
    }
    pendingResult = result
    pickerMode = .folder

    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
    picker.delegate = self
    picker.allowsMultipleSelection = false
    if let directoryPath, !directoryPath.isEmpty {
      picker.directoryURL = URL(fileURLWithPath: directoryPath, isDirectory: true)
    } else if let videoURL = currentVideoURL {
      picker.directoryURL = videoURL.deletingLastPathComponent()
    }
    present(picker, result: result)
  }

  private func present(_ picker: UIDocumentPickerViewController, result: @escaping FlutterResult) {
    guard let controller = topViewController() else {
      pendingResult = nil
      result(FlutterError(code: "no_ui", message: "Unable to present the Files picker.", details: nil))
      return
    }
    controller.present(picker, animated: true)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    pendingResult?(nil)
    pendingResult = nil
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let result = pendingResult else { return }
    pendingResult = nil
    guard let url = urls.first else {
      result(nil)
      return
    }

    switch pickerMode {
    case .video:
      handlePickedVideo(url, result: result)
    case .folder:
      handlePickedFolder(url, result: result)
    }
  }

  private func handlePickedVideo(_ url: URL, result: @escaping FlutterResult) {
    do {
      result(try openVideoURL(url))
    } catch {
      result(FlutterError(code: "open_failed", message: error.localizedDescription, details: nil))
    }
  }

  private func handleIncoming(_ url: URL) {
    do {
      let payload = try openVideoURL(url)
      pendingIncomingPayload = payload
      incomingSink?(payload)
    } catch {
      pendingIncomingPayload = [
        "error": error.localizedDescription,
      ]
      incomingSink?(pendingIncomingPayload)
    }
  }

  private func openVideoURL(_ url: URL) throws -> [String: Any] {
    let ext = url.pathExtension.lowercased()
    guard Self.allowedExtensions.contains(ext) else {
      throw NSError(
        domain: "videoipad",
        code: 2,
        userInfo: [NSLocalizedDescriptionKey: "Choose an .avi, .mkv, or .mp4 file."]
      )
    }

    releaseAccess()
    beginAccess(url)
    currentVideoURL = url
    let bookmark = try makeBookmark(url)
    return videoPayload(url: url, bookmark: bookmark)
  }

  private func handlePickedFolder(_ url: URL, result: @escaping FlutterResult) {
    beginAccess(url)
    currentFolderURL = url
    do {
      let bookmark = try makeBookmark(url)
      result([
        "path": url.path,
        "bookmark": bookmark,
        "canWriteProgress": canWriteProgress(),
      ])
    } catch {
      result(FlutterError(code: "bookmark", message: error.localizedDescription, details: nil))
    }
  }

  private func restore(arguments: [String: Any]?, result: @escaping FlutterResult) {
    guard let videoBookmark = arguments?["videoBookmark"] as? String, !videoBookmark.isEmpty else {
      result(nil)
      return
    }

    do {
      releaseAccess()
      let videoURL = try resolveBookmark(videoBookmark)
      beginAccess(videoURL)
      currentVideoURL = videoURL

      var folderBookmark = arguments?["folderBookmark"] as? String
      if let folderBookmark, !folderBookmark.isEmpty {
        let folderURL = try resolveBookmark(folderBookmark)
        beginAccess(folderURL)
        currentFolderURL = folderURL
      } else {
        folderBookmark = nil
      }

      guard FileManager.default.isReadableFile(atPath: videoURL.path) else {
        result(FlutterError(
          code: "unavailable",
          message: "The last video is not available. Plug in the USB drive or open the file again.",
          details: nil
        ))
        return
      }

      var payload = videoPayload(url: videoURL, bookmark: videoBookmark)
      if let folderBookmark {
        payload["folderBookmark"] = folderBookmark
      }
      result(payload)
    } catch {
      result(FlutterError(
        code: "unavailable",
        message: "The last video is not available. Plug in the USB drive or open the file again.",
        details: error.localizedDescription
      ))
    }
  }

  private func videoPayload(url: URL, bookmark: String) -> [String: Any] {
    [
      "path": url.path,
      "name": url.lastPathComponent,
      "directoryPath": url.deletingLastPathComponent().path,
      "bookmark": bookmark,
      "canWriteProgress": canWriteProgress(),
    ]
  }

  private func canWriteProgress() -> Bool {
    guard currentVideoURL != nil else { return false }
    let probeURL = progressDirectoryURL()?.appendingPathComponent(".videoipad-write-probe")
    guard let probeURL else { return false }
    do {
      try coordinatedWrite(contents: "ok", to: probeURL)
      try? FileManager.default.removeItem(at: probeURL)
      return true
    } catch {
      return false
    }
  }

  private func readProgress(result: @escaping FlutterResult) {
    guard let url = progressFileURL() else {
      result(nil)
      return
    }
    var coordinatorError: NSError?
    var contents: String?
    NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinatorError) { readable in
      contents = try? String(contentsOf: readable, encoding: .utf8)
    }
    if coordinatorError != nil {
      result(nil)
      return
    }
    result(contents)
  }

  private func writeProgress(contents: String, result: @escaping FlutterResult) {
    guard let url = progressFileURL() else {
      result(FlutterError(code: "no_video", message: "No video is open.", details: nil))
      return
    }
    do {
      try coordinatedWrite(contents: contents, to: url)
      result(url.path)
    } catch {
      result(FlutterError(code: "write_failed", message: error.localizedDescription, details: nil))
    }
  }

  private func copyToCache(result: @escaping FlutterResult) {
    guard let source = currentVideoURL else {
      result(FlutterError(code: "no_video", message: "No video is open.", details: nil))
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(source.lastPathComponent)
        if FileManager.default.fileExists(atPath: destination.path) {
          try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: source, to: destination)
        DispatchQueue.main.async {
          result(destination.path)
        }
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(code: "copy_failed", message: error.localizedDescription, details: nil))
        }
      }
    }
  }

  private func progressDirectoryURL() -> URL? {
    currentVideoURL?.deletingLastPathComponent()
  }

  private func progressFileURL() -> URL? {
    guard let videoURL = currentVideoURL else { return nil }
    return videoURL.deletingLastPathComponent().appendingPathComponent(".\(videoURL.lastPathComponent)")
  }

  private func coordinatedWrite(contents: String, to url: URL) throws {
    var coordinatorError: NSError?
    var writeError: Error?
    NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinatorError) { writable in
      do {
        try contents.write(to: writable, atomically: true, encoding: .utf8)
      } catch {
        writeError = error
      }
    }
    if let coordinatorError {
      throw coordinatorError
    }
    if let writeError {
      throw writeError
    }
  }

  private func makeBookmark(_ url: URL) throws -> String {
    let data = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
    return data.base64EncodedString()
  }

  private func resolveBookmark(_ base64: String) throws -> URL {
    guard let data = Data(base64Encoded: base64) else {
      throw NSError(domain: "videoipad", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid bookmark."])
    }
    var stale = false
    return try URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
  }

  private func beginAccess(_ url: URL) {
    _ = url.startAccessingSecurityScopedResource()
    accessedURLs.append(url)
  }

  private func releaseAccess() {
    for url in accessedURLs {
      url.stopAccessingSecurityScopedResource()
    }
    accessedURLs.removeAll()
    currentVideoURL = nil
    currentFolderURL = nil
  }

  private func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
    var controller = window?.rootViewController
    while let presented = controller?.presentedViewController {
      controller = presented
    }
    return controller
  }
}
