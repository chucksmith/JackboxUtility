import 'dart:ffi';
import 'dart:io';
import 'dart:math' show max;

import 'package:ffi/ffi.dart';
import 'package:jackbox_patcher/services/gamepad/gamepad_mapper.dart';
import 'package:jackbox_patcher/services/gamepad/sources/abstract_gamepad_source.dart';
import 'package:jackbox_patcher/services/logger/logger.dart';

/// Reads the controllers with the Linux input events (/dev/input/event*). Only works on Linux.
///
/// Every device with a gamepad south button (BTN_SOUTH) is read, so it works with the Xbox controllers, with the
/// virtual controllers of Steam Input (Steam Deck, SteamOS game mode) and with the other controllers whose driver
/// uses the standard gamepad codes. When Steam Input controllers are there, only they are used: Steam already
/// reads the real controllers, applies the user's layout and silences them while its own menus are open.
///
/// The devices are opened non-blocking and their events are read on each [read], so nothing waits on a controller
/// and closing them is immediate. The user needs read access to the device, which logind gives to the user of the
/// seat for joysticks.
class EvdevGamepadSource implements AbstractGamepadSource {
  /// New and removed controllers are looked for this often
  static const Duration scanInterval = Duration(seconds: 2);

  static const String _inputClassDir = "/sys/class/input";

  /// Vendor and product of the virtual controllers of Steam Input
  static const String _steamVirtualId = "28de:11ff";

  // Event types and codes, see linux/input-event-codes.h
  static const int evSyn = 0x00;
  static const int evKey = 0x01;
  static const int evAbs = 0x03;
  static const int synDropped = 0x03;
  static const int btnSouth = 0x130;
  static const int absX = 0x00;
  static const int absY = 0x01;
  static const int absZ = 0x02;
  static const int absRy = 0x04;
  static const int absRz = 0x05;
  static const int absGas = 0x09;
  static const int absBrake = 0x0a;
  static const int absHat0x = 0x10;
  static const int absHat0y = 0x11;

  /// Buttons used by the app. The Xbox layout is used, like XInput: the Xbox X button is BTN_X (0x133). That's right
  /// for xpad and Steam Input; hid-playstation and hid-nintendo use positional codes, where 0x133 is the top button
  /// (BTN_NORTH), so without Steam Input X is the top button on those controllers.
  static const Map<int, int> buttonBits = {
    0x130: GamepadButtons.a, // BTN_SOUTH / BTN_A
    0x131: GamepadButtons.b, // BTN_EAST / BTN_B
    0x133: GamepadButtons.x, // BTN_X
    0x136: GamepadButtons.leftShoulder, // BTN_TL
    0x137: GamepadButtons.rightShoulder, // BTN_TR
    0x13a: GamepadButtons.view, // BTN_SELECT
    0x220: GamepadButtons.dpadUp, // BTN_DPAD_UP
    0x221: GamepadButtons.dpadDown, // BTN_DPAD_DOWN
    0x222: GamepadButtons.dpadLeft, // BTN_DPAD_LEFT
    0x223: GamepadButtons.dpadRight, // BTN_DPAD_RIGHT
  };

  final _Libc _libc = _Libc();
  final Map<String, _EvdevPad> _pads = {};

  /// Devices that couldn't be opened, they're tried again on each scan
  final Set<String> _unreadable = {};
  Duration? _lastScan;

  @override
  bool get anyConnected => _pads.isNotEmpty;

  @override
  List<GamepadSnapshot> read(Duration now) {
    if (_lastScan == null || now - _lastScan! >= scanInterval) {
      _lastScan = now;
      _scan();
    }
    for (_EvdevPad pad in _pads.values) {
      pad.drain();
    }
    Iterable<_EvdevPad> pads = _pads.values;
    if (pads.any((pad) => pad.isSteamVirtual)) {
      pads = pads.where((pad) => pad.isSteamVirtual);
    }
    return [for (_EvdevPad pad in pads) pad.snapshot()];
  }

  /// Opens the controllers that were connected since the last scan, and closes the ones that are gone
  void _scan() {
    Set<String> present = {};
    try {
      for (FileSystemEntity entity in Directory(_inputClassDir).listSync()) {
        String name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
        if (name.startsWith("event")) {
          present.add(name);
        }
      }
    } catch (e) {
      return;
    }
    for (String name in _pads.keys.where((name) => !present.contains(name)).toList()) {
      _EvdevPad pad = _pads.remove(name)!;
      JULogger().i("[GAMEPAD] Controller removed: ${pad.name} ($name)");
      pad.close();
    }
    _unreadable.retainAll(present);

    for (String name in present) {
      if (_pads.containsKey(name)) {
        continue;
      }
      // A device that fails here is skipped, it doesn't stop the others
      try {
        String devicePath = "$_inputClassDir/$name/device";
        if (!_hasBit(_readText("$devicePath/capabilities/key"), btnSouth)) {
          continue;
        }
        String deviceName = _readText("$devicePath/name") ?? name;
        String id = "${_readText("$devicePath/id/vendor")}:${_readText("$devicePath/id/product")}";
        _EvdevPad? pad = _EvdevPad.open(_libc, "/dev/input/$name", deviceName, id == _steamVirtualId);
        if (pad == null) {
          // Usually no access to the device, or not yet: udev may still be setting it up
          if (_unreadable.add(name)) {
            JULogger().w("[GAMEPAD] Can't read $deviceName ($name)");
          }
          continue;
        }
        _unreadable.remove(name);
        _pads[name] = pad;
        JULogger().i("[GAMEPAD] Controller found: $deviceName ($name, $id)");
      } catch (e) {
        JULogger().w("[GAMEPAD] Failed to open $name: $e");
      }
    }
  }

  /// Whether [bit] is set in a bit field of the sysfs capabilities: words in hex, the last one has the bits 0 to 63
  /// (0 to 31 on 32-bit kernels)
  static bool _hasBit(String? field, int bit) {
    if (field == null || field.isEmpty) {
      return false;
    }
    List<String> words = field.trim().split(" ");
    int wordBits = sizeOf<IntPtr>() * 8;
    int index = words.length - 1 - bit ~/ wordBits;
    if (index < 0) {
      return false;
    }
    BigInt word = BigInt.parse(words[index], radix: 16);
    return (word >> (bit % wordBits)) & BigInt.one == BigInt.one;
  }

  static String? _readText(String path) {
    try {
      return File(path).readAsStringSync().trim();
    } catch (e) {
      return null;
    }
  }

  @override
  void dispose() {
    for (_EvdevPad pad in _pads.values) {
      pad.close();
    }
    _pads.clear();
    _unreadable.clear();
    _libc.dispose();
  }
}

/// Range of an axis, from EVIOCGABS
class _AxisRange {
  final int min;
  final int max;

  const _AxisRange(this.min, this.max);

  /// [value] from -32768 to 32767, the middle of the range being 0
  int toStick(int value) {
    if (max <= min) return 0;
    return ((value - min) * 65535 ~/ (max - min) - 32768).clamp(-32768, 32767);
  }

  /// [value] from 0 to 255
  int toTrigger(int value) {
    if (max <= min) return 0;
    return ((value - min) * 255 ~/ (max - min)).clamp(0, 255);
  }

  /// -1, 0 or 1 for a hat
  int toHat(int value) {
    int middle = (min + max) ~/ 2;
    return value < middle ? -1 : (value > middle ? 1 : 0);
  }
}

/// The state of one controller, kept up to date from its events
class _EvdevPad {
  /// struct input_event: a timeval (two longs), then type (u16), code (u16) and value (s32)
  static final int _wordSize = sizeOf<IntPtr>();
  static final int _eventSize = 2 * _wordSize + 8;
  static final int _typeOffset = 2 * _wordSize;
  static const int _bufferEvents = 64;

  final _Libc _libc;
  final int _fd;
  final String name;
  final bool isSteamVirtual;
  final Pointer<Uint8> _buffer = calloc<Uint8>(_eventSize * _bufferEvents);
  final Map<int, _AxisRange> _ranges = {};

  /// Axis of the right stick, and those of the triggers. Pads with ABS_GAS or ABS_BRAKE (e.g. Stadia) use ABS_Z and
  /// ABS_RZ for the right stick; the xpad-like ones use ABS_RY for it and ABS_Z and ABS_RZ for the triggers.
  late final int _rightYAxis;
  late final Set<int> _triggerAxes;

  int _buttons = 0;
  int _hatX = 0;
  int _hatY = 0;
  int _leftX = 0;
  int _leftY = 0;
  int _rightY = 0;
  final Map<int, int> _triggers = {};

  _EvdevPad._(this._libc, this._fd, this.name, this.isSteamVirtual) {
    for (int axis in const [
      EvdevGamepadSource.absX,
      EvdevGamepadSource.absY,
      EvdevGamepadSource.absZ,
      EvdevGamepadSource.absRy,
      EvdevGamepadSource.absRz,
      EvdevGamepadSource.absGas,
      EvdevGamepadSource.absBrake,
      EvdevGamepadSource.absHat0x,
      EvdevGamepadSource.absHat0y
    ]) {
      _AxisRange? range = _libc.absRange(_fd, axis);
      if (range != null) {
        _ranges[axis] = range;
      }
    }
    if (_ranges.containsKey(EvdevGamepadSource.absGas) || _ranges.containsKey(EvdevGamepadSource.absBrake)) {
      _rightYAxis = EvdevGamepadSource.absRz;
      _triggerAxes = const {EvdevGamepadSource.absGas, EvdevGamepadSource.absBrake};
    } else {
      _rightYAxis = EvdevGamepadSource.absRy;
      _triggerAxes = const {EvdevGamepadSource.absZ, EvdevGamepadSource.absRz};
    }
  }

  /// Null if the device can't be opened
  static _EvdevPad? open(_Libc libc, String path, String name, bool isSteamVirtual) {
    int fd = libc.openNonBlocking(path);
    if (fd < 0) {
      return null;
    }
    return _EvdevPad._(libc, fd, name, isSteamVirtual);
  }

  /// Reads the events waiting. A failed read means no more events (EAGAIN) or a removed device (ENODEV); a removed
  /// one is closed by the next scan, as its node is gone.
  void drain() {
    while (true) {
      int read = _libc.read(_fd, _buffer, _eventSize * _bufferEvents);
      if (read <= 0) {
        return;
      }
      for (int offset = 0; offset + _eventSize <= read; offset += _eventSize) {
        int type = (_buffer + offset + _typeOffset).cast<Uint16>().value;
        int code = (_buffer + offset + _typeOffset + 2).cast<Uint16>().value;
        int value = (_buffer + offset + _typeOffset + 4).cast<Int32>().value;
        _onEvent(type, code, value);
      }
      if (read < _eventSize * _bufferEvents) {
        return;
      }
    }
  }

  void _onEvent(int type, int code, int value) {
    if (type == EvdevGamepadSource.evSyn && code == EvdevGamepadSource.synDropped) {
      // Events were lost, the state is unknown: start again from nothing pressed. The service ignores what is held
      // until it's released anyway.
      _buttons = 0;
      _hatX = _hatY = _leftX = _leftY = _rightY = 0;
      _triggers.clear();
    } else if (type == EvdevGamepadSource.evKey) {
      int? bit = EvdevGamepadSource.buttonBits[code];
      if (bit != null) {
        _buttons = value != 0 ? _buttons | bit : _buttons & ~bit;
      }
    } else if (type == EvdevGamepadSource.evAbs) {
      _AxisRange? range = _ranges[code];
      if (range == null) {
        return;
      }
      if (code == EvdevGamepadSource.absX) {
        _leftX = range.toStick(value);
      } else if (code == EvdevGamepadSource.absY) {
        // Down is positive on Linux, up is positive in GamepadSnapshot
        _leftY = -range.toStick(value) - 1;
      } else if (code == _rightYAxis) {
        _rightY = -range.toStick(value) - 1;
      } else if (_triggerAxes.contains(code)) {
        _triggers[code] = range.toTrigger(value);
      } else if (code == EvdevGamepadSource.absHat0x) {
        _hatX = range.toHat(value);
      } else if (code == EvdevGamepadSource.absHat0y) {
        _hatY = range.toHat(value);
      }
    }
  }

  GamepadSnapshot snapshot() {
    int hat = (_hatX < 0 ? GamepadButtons.dpadLeft : 0) |
        (_hatX > 0 ? GamepadButtons.dpadRight : 0) |
        (_hatY < 0 ? GamepadButtons.dpadUp : 0) |
        (_hatY > 0 ? GamepadButtons.dpadDown : 0);
    return (
      buttons: _buttons | hat,
      leftX: _leftX,
      leftY: _leftY.clamp(-32768, 32767),
      rightY: _rightY.clamp(-32768, 32767),
      trigger: _triggers.values.fold(0, max)
    );
  }

  void close() {
    _libc.close(_fd);
    calloc.free(_buffer);
  }
}

/// The few libc calls needed to read the input devices without blocking
class _Libc {
  static const int _oRdonly = 0;
  static const int _oNonblock = 0x800;
  static const int _oCloexec = 0x80000;

  final DynamicLibrary _lib = DynamicLibrary.process();
  late final int Function(Pointer<Utf8>, int) _open =
      _lib.lookupFunction<Int32 Function(Pointer<Utf8>, Int32), int Function(Pointer<Utf8>, int)>("open");
  late final int Function(int, Pointer<Uint8>, int) _read =
      _lib.lookupFunction<IntPtr Function(Int32, Pointer<Uint8>, IntPtr), int Function(int, Pointer<Uint8>, int)>(
          "read");
  late final int Function(int) _close = _lib.lookupFunction<Int32 Function(Int32), int Function(int)>("close");
  late final int Function(int, int, Pointer<Int32>) _ioctl = _lib.lookupFunction<
      Int32 Function(Int32, UnsignedLong, VarArgs<(Pointer<Int32>,)>), int Function(int, int, Pointer<Int32>)>("ioctl");

  /// struct input_absinfo: value, minimum, maximum, fuzz, flat, resolution
  final Pointer<Int32> _absInfo = calloc<Int32>(6);

  int openNonBlocking(String path) {
    Pointer<Utf8> nativePath = path.toNativeUtf8();
    try {
      return _open(nativePath, _oRdonly | _oNonblock | _oCloexec);
    } finally {
      calloc.free(nativePath);
    }
  }

  int read(int fd, Pointer<Uint8> buffer, int length) => _read(fd, buffer, length);

  void close(int fd) => _close(fd);

  /// EVIOCGABS(axis) = _IOR('E', 0x40 + axis, struct input_absinfo). Null if the device doesn't have the axis.
  _AxisRange? absRange(int fd, int axis) {
    int request = (2 << 30) | (24 << 16) | (0x45 << 8) | (0x40 + axis);
    if (_ioctl(fd, request, _absInfo) < 0) {
      return null;
    }
    return _AxisRange(_absInfo[1], _absInfo[2]);
  }

  void dispose() {
    calloc.free(_absInfo);
  }
}
