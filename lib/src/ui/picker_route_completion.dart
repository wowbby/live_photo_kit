import 'package:flutter/material.dart';

/// Delivers a prepared selection to its album route once it becomes current.
/// The host may push a dialog over that route while preparation is pending.
class PickerRouteCompletion<T> {
  ModalRoute<dynamic>? _pendingRoute;
  VoidCallback? _pending;

  void finish(ModalRoute<dynamic> route, T result,
      {Future<void> Function()? beforePop}) {
    void pop() => _whenCurrent(route, () => route.navigator!.pop(result));
    if (beforePop == null) {
      pop();
      return;
    }
    _whenCurrent(route, () async {
      try {
        await beforePop().timeout(const Duration(milliseconds: 500));
      } catch (_) {
        // A missing transition frame must never consume the picker result.
      }
      pop();
    });
  }

  void _whenCurrent(ModalRoute<dynamic> route, VoidCallback action) {
    if (route.isCurrent) {
      action();
    } else if (route.isActive) {
      _pendingRoute = route;
      _pending = action;
    }
  }

  void observe(BuildContext context) {
    if (ModalRoute.isCurrentOf(context) != true || _pendingRoute == null) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final route = _pendingRoute;
      if (route == null || !route.isCurrent) return;
      final action = _pending;
      _pendingRoute = null;
      _pending = null;
      action?.call();
    });
  }
}

/// Child routes owned by one picker visit. A host dialog may be above them.
class PickerChildRoutes {
  final _children = <TransitionRoute<dynamic>>{};
  bool _closed = false;
  bool get closed => _closed;

  Future<T?> push<T>(NavigatorState navigator, TransitionRoute<T> route) async {
    if (_closed) return null;
    _children.add(route);
    try {
      // Some Flutter versions don't resolve popped when removing a route.
      return await Future.any([navigator.push(route), route.completed]);
    } finally {
      _children.remove(route);
    }
  }

  void close() {
    _closed = true;
    for (final route in _children.toList().reversed) {
      if (route.isActive) route.navigator!.removeRoute(route);
    }
  }
}

Future<T?> showPickerDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  PickerChildRoutes? routes,
  bool useRootNavigator = true,
  Color? barrierColor,
}) {
  if (routes == null) {
    return showDialog<T>(
        context: context,
        builder: builder,
        useRootNavigator: useRootNavigator,
        barrierColor: barrierColor);
  }
  final navigator = Navigator.of(context, rootNavigator: useRootNavigator);
  return routes.push(
      navigator,
      DialogRoute<T>(
          context: context,
          builder: builder,
          themes: InheritedTheme.capture(from: context, to: navigator.context),
          barrierColor: barrierColor ??
              DialogTheme.of(context).barrierColor ??
              Colors.black54));
}
