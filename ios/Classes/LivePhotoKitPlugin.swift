import Flutter
import UIKit

/// GeneratedPluginRegistrant owns registration; host scene setup stays with the app.
public final class LivePhotoKitPlugin: NSObject, FlutterPlugin {
    private var adapter: LivePhotoMediaAdapter?
    private var inlineFactory: InlineMotionViewFactory?

    public static func register(with registrar: FlutterPluginRegistrar) {
        let plugin = LivePhotoKitPlugin()
        let messenger = registrar.messenger()
        plugin.adapter = LivePhotoMediaAdapter(messenger: messenger) { [weak messenger] in
            guard let messenger = messenger else { return nil }
            return presenter(for: messenger)
        }
        if let adapter = plugin.adapter {
            let factory = InlineMotionViewFactory(messenger: messenger, adapter: adapter)
            plugin.inlineFactory = factory
            registrar.register(factory, withId: "live_photo_kit/inline_motion")
        }
        // Publishing opts into Flutter's engine-detachment callback.
        registrar.publish(plugin)
    }

    public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
        inlineFactory?.dispose()
        inlineFactory = nil
        adapter?.dispose()
        adapter = nil
    }

    /// This SDK has no registrar.viewController. Match the actual messenger,
    /// including embedded Flutter views, rather than choosing an unrelated key window.
    private static func presenter(for messenger: FlutterBinaryMessenger) -> UIViewController? {
        for scene in UIApplication.shared.connectedScenes {
            guard let scene = scene as? UIWindowScene, scene.activationState == .foregroundActive else { continue }
            for window in scene.windows where !window.isHidden && window.alpha > 0 {
                if let root = window.rootViewController,
                   let controller = findFlutter(in: root, messenger: messenger) { return controller }
            }
        }
        return nil
    }

    private static func findFlutter(in controller: UIViewController,
                                    messenger: FlutterBinaryMessenger) -> FlutterViewController? {
        if let flutter = controller as? FlutterViewController,
           flutter.binaryMessenger === messenger, flutter.viewIfLoaded?.window != nil,
           !flutter.isBeingDismissed { return flutter }
        if let presented = controller.presentedViewController,
           let flutter = findFlutter(in: presented, messenger: messenger) { return flutter }
        for child in controller.children where child.viewIfLoaded?.window != nil {
            if let flutter = findFlutter(in: child, messenger: messenger) { return flutter }
        }
        return nil
    }
}
