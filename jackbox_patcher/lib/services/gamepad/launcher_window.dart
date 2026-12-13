import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/widgets.dart';
import 'package:jackbox_patcher/services/logger/logger.dart';
import 'package:win32/win32.dart';

/// Tells whether the app window is the one in front.
///
/// Controller inputs are ignored while it isn't, so they're left to the game,
/// the other app or the native dialog (e.g. the folder picker) in front. This
/// doesn't depend on the library used to read the controllers.
abstract class LauncherWindow {
  factory LauncherWindow() => Platform.isWindows ? Win32LauncherWindow() : LifecycleLauncherWindow();

  bool isInFront();

  void dispose();
}

/// Uses the app lifecycle: the Linux embedder makes the app inactive when its
/// window loses the focus. Before the first change, the window is in front.
class LifecycleLauncherWindow with WidgetsBindingObserver implements LauncherWindow {
  AppLifecycleState? _state;

  LifecycleLauncherWindow() {
    _state = WidgetsBinding.instance.lifecycleState;
    JULogger().i("[GAMEPAD] App lifecycle at start: $_state");
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    JULogger().i("[GAMEPAD] App lifecycle: $state");
    _state = state;
  }

  @override
  bool isInFront() => _state == null || _state == AppLifecycleState.resumed;

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
  }
}

/// Uses the Win32 foreground window. Only works on Windows.
class Win32LauncherWindow implements LauncherWindow {
  /// Window class of the app window (see windows/runner/win32_window.cpp)
  static const String windowClass = "FLUTTER_RUNNER_WIN32_WINDOW";

  static const int _classNameLength = 256;

  final Pointer<Uint32> _processId = calloc<Uint32>();
  final Pointer<Utf16> _className = wsalloc(_classNameLength);
  int _lastForegroundWindow = 0;
  bool _lastForegroundIsLauncher = false;

  @override
  bool isInFront() {
    int window = GetForegroundWindow();
    if (window != _lastForegroundWindow) {
      _lastForegroundWindow = window;
      _lastForegroundIsLauncher = _isLauncherWindow(window);
    }
    return _lastForegroundIsLauncher;
  }

  bool _isLauncherWindow(int window) {
    if (window == 0) {
      return false;
    }
    GetWindowThreadProcessId(window, _processId);
    if (_processId.value != GetCurrentProcessId()) {
      return false;
    }
    GetClassName(window, _className, _classNameLength);
    return _className.toDartString() == windowClass;
  }

  @override
  void dispose() {
    free(_processId);
    free(_className);
  }
}
