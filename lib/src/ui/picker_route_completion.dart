import 'package:flutter/widgets.dart';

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
