// This source code is a part of Project Violet.
// Copyright (C) 2020-2024. violet-team. Licensed under the Apache-2.0 License.

import 'package:flutter/foundation.dart';
import 'package:violet/pages/viewer/viewer_controller.dart';

typedef ViewerContextCallback = Future Function(ViewerController);

class ViewerContext {
  static final List<ViewerController> _c = <ViewerController>[];
  static final ValueNotifier<bool> _onlineViewerActive = ValueNotifier<bool>(
    false,
  );

  static ValueListenable<bool> get onlineViewerActive => _onlineViewerActive;
  static bool get hasActiveOnlineViewer => _onlineViewerActive.value;

  static void _syncOnlineViewerState() {
    final active = _c.any((controller) => controller.provider.useProvider);
    if (_onlineViewerActive.value != active) {
      _onlineViewerActive.value = active;
    }
  }

  static void push(ViewerController c) {
    _c.add(c);
    _syncOnlineViewerState();
  }

  static void pop([ViewerController? c]) {
    if (_c.isEmpty) return;
    if (c != null) {
      _c.remove(c);
    } else {
      _c.removeLast();
    }
    _syncOnlineViewerState();
  }

  static void signal(ViewerContextCallback callback) {
    if (_c.isNotEmpty) {
      callback(_c.last);
    }
  }
}
