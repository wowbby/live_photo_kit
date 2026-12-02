import 'package:flutter/widgets.dart';

/// Delivers a prepared selection to its album route once it becomes current.
/// The host may push a dialog over that route while preparation is pending.
class PickerRouteCompletion<T> {
  ModalRoute<dynamic>? _pendingRoute;
  T? _pendingResult;

  void finish(ModalRoute<dynamic> route, T result) {
    if (route.isCurrent) {
      route.navigator!.pop(result);
    } else if (route.isActive) {
      _pendingRoute = route;
      _pendingResult = result;
    }
  }

  void observe(BuildContext context) {
    if (ModalRoute.isCurrentOf(context) != true || _pendingRoute == null) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final route = _pendingRoute;
      if (route == null || !route.isCurrent) return;
      final result = _pendingResult;
      _pendingRoute = null;
      _pendingResult = null;
      route.navigator!.pop(result);
    });
  }
}
