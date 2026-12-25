import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart';

import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/input_model.dart';

import './gestures.dart';

class RawKeyFocusScope extends StatelessWidget {
  final FocusNode? focusNode;
  final ValueChanged<bool>? onFocusChange;
  final InputModel inputModel;
  final Widget child;

  RawKeyFocusScope({
    this.focusNode,
    this.onFocusChange,
    required this.inputModel,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    // https://github.com/flutter/flutter/issues/154053
    final useRawKeyEvents = isLinux && !isWeb;
    // FIXME: On Windows, `AltGr` will generate `Alt` and `Control` key events,
    // while `Alt` and `Control` are separated key events for en-US input method.
    return FocusScope(
        autofocus: true,
        child: Focus(
            autofocus: true,
            canRequestFocus: true,
            focusNode: focusNode,
            onFocusChange: onFocusChange,
            onKey: useRawKeyEvents
                ? (FocusNode data, RawKeyEvent event) =>
                    inputModel.handleRawKeyEvent(event)
                : null,
            onKeyEvent: useRawKeyEvents
                ? null
                : (FocusNode node, KeyEvent event) =>
                    inputModel.handleKeyEvent(event),
            child: child));
  }
}

// For virtual mouse when using the mouse mode on mobile.
// Special hold-drag mode: one finger holds a button (left/right button), another finger pans.
// This flag is to override the scale gesture to a pan gesture.
bool isSpecialHoldDragActive = false;
// Cache the last focal point to calculate deltas in special hold-drag mode.
Offset _lastSpecialHoldDragFocalPoint = Offset.zero;

class RawTouchGestureDetectorRegion extends StatefulWidget {
  final Widget child;
  final FFI ffi;
  final bool isCamera;
  late final InputModel inputModel = ffi.inputModel;
  late final FfiModel ffiModel = ffi.ffiModel;

  RawTouchGestureDetectorRegion({
    required this.child,
    required this.ffi,
    this.isCamera = false,
  });

  @override
  State<RawTouchGestureDetectorRegion> createState() =>
      _RawTouchGestureDetectorRegionState();
}

/// touchMode only:
///   LongPress -> right click
///   OneFingerPan -> start/end -> left down start/end
///   onDoubleTapDown -> move to
///   onLongPressDown => move to
///
/// mouseMode only:
///   DoubleFiner -> right click
///   HoldDrag -> left drag
class _RawTouchGestureDetectorRegionState
    extends State<RawTouchGestureDetectorRegion> {
  Offset _cacheLongPressPosition = Offset(0, 0);
  // Timestamp of the last long press event.
  int _cacheLongPressPositionTs = 0;
  double _mouseScrollIntegral = 0; // mouse scroll speed controller
  double _scale = 1;
  bool _scaleResetTriggered = false;
  // Low-level two-finger touch tracker for reliable global wheel scrolling
  final Map<int, Offset> _touchPointers = {};
  double? _twoTouchInitialDist;
  Offset? _twoTouchInitialCenter;
  Offset? _twoTouchLastCenter;
  String _twoTouchAction = 'none'; // 'none' | 'scale' | 'scroll'
  double _twoTouchScrollAccum = 0.0;
  int _twoTouchDownMs = 0;
  bool _twoTouchMoved = false;

  // Dedicated state machine for full-screen Pointer Mode (never jumps/resets cursor)
  int? _ptrActiveId;
  Offset _ptrDownPos = Offset.zero;
  int _ptrDownMs = 0;
  bool _ptrMoved = false;
  bool _ptrHoldReady = false;
  bool _ptrDragging = false;
  bool _ptrMultiTouchSeen = false;
  Timer? _ptrHoldTimer;

  // Workaround tap down event when two fingers are used to scale(mobile)
  TapDownDetails? _lastTapDownDetails;

  PointerDeviceKind? lastDeviceKind;

  // For touch mode, onDoubleTap
  // `onDoubleTap()` does not provide the position of the tap event.
  Offset _lastPosOfDoubleTapDown = Offset.zero;
  bool _touchModePanStarted = false;
  Offset _doubleFinerTapPosition = Offset.zero;

  // For mouse mode, we need to block the events when the cursor is in a blocked area.
  // So we need to cache the last tap down position.
  Offset? _lastTapDownPositionForMouseMode;
  // Cache global position for onTap (which lacks position info).
  Offset? _lastTapDownGlobalPosition;

  FFI get ffi => widget.ffi;
  FfiModel get ffiModel => widget.ffiModel;
  InputModel get inputModel => widget.inputModel;
  bool get handleTouch => (isDesktop || isWebDesktop) || ffiModel.touchMode;
  bool get isPointerMode => isMobile && !ffiModel.touchMode && ffiModel.pointerMode;
  SessionID get sessionId => ffi.sessionId;
  bool get canvasLocked => isMobile && ffi.canvasModel.locked;

  @override
  void dispose() {
    _ptrHoldTimer?.cancel();
    super.dispose();
  }

  void _resetTwoTouchTracker() {
    _twoTouchInitialDist = null;
    _twoTouchInitialCenter = null;
    _twoTouchLastCenter = null;
    _twoTouchAction = 'none';
    _twoTouchScrollAccum = 0.0;
    _twoTouchDownMs = 0;
    _twoTouchMoved = false;
  }

  void _cancelPtrHoldTimer() {
    _ptrHoldTimer?.cancel();
    _ptrHoldTimer = null;
  }

  void _movePointerByDelta(Offset localDelta) {
    final speed = inputModel.androidCursorSpeed.value;
    final scale = ffi.canvasModel.scale;
    final dx = localDelta.dx * speed / (scale > 0 ? scale : 1.0);
    final dy = localDelta.dy * speed / (scale > 0 ? scale : 1.0);
    if (dx == 0 && dy == 0) return;

    if (inputModel.isRelativeMouseModeSupported) {
      inputModel.sendPointerModeRelativeMove(dx, dy);
      final rect = ffi.ffiModel.rect;
      if (rect != null) {
        ffi.cursorModel.ensureCursorInitialized();
        final cur = ffi.cursorModel.offset;
        final nx = (cur.dx + dx)
            .clamp(rect.left, max(rect.left, rect.right - 1))
            .toDouble();
        final ny = (cur.dy + dy)
            .clamp(rect.top, max(rect.top, rect.bottom - 1))
            .toDouble();
        ffi.cursorModel.setLocalRemotePos(nx, ny);
      }
      return;
    }

    final rect = ffi.ffiModel.rect;
    if (rect == null) return;
    ffi.cursorModel.ensureCursorInitialized();
    final cur = ffi.cursorModel.offset;
    final nx = (cur.dx + dx)
        .clamp(rect.left, max(rect.left, rect.right - 1))
        .toDouble();
    final ny = (cur.dy + dy)
        .clamp(rect.top, max(rect.top, rect.bottom - 1))
        .toDouble();
    ffi.cursorModel.setLocalRemotePos(nx, ny);
    inputModel.moveMouse(nx, ny);
  }

  void _tapAtCurrentPointer(MouseButtons button) async {
    if (!inputModel.isRelativeMouseModeSupported) {
      ffi.cursorModel.ensureCursorInitialized();
      final cur = ffi.cursorModel.offset;
      await inputModel.moveMouse(cur.dx, cur.dy);
    }
    await inputModel.tap(button);
  }

  void _onRawTouchDown(PointerDownEvent e) {
    if (!isMobile || e.kind != PointerDeviceKind.touch) return;
    _touchPointers[e.pointer] = e.localPosition;
    if (_touchPointers.length == 2) {
      _ptrMultiTouchSeen = true;
      _cancelPtrHoldTimer();
      if (_ptrDragging) {
        _ptrDragging = false;
        inputModel.sendMouse('up', MouseButtons.left);
      }
      _ptrActiveId = null;
      final pts = _touchPointers.values.toList();
      _twoTouchInitialDist = (pts[0] - pts[1]).distance;
      final center = (pts[0] + pts[1]) / 2.0;
      _twoTouchInitialCenter = center;
      _twoTouchLastCenter = center;
      _twoTouchAction = 'none';
      _twoTouchScrollAccum = 0.0;
      _twoTouchDownMs = DateTime.now().millisecondsSinceEpoch;
      _twoTouchMoved = false;
      return;
    } else if (_touchPointers.length > 2) {
      _ptrMultiTouchSeen = true;
      _cancelPtrHoldTimer();
      _ptrActiveId = null;
      _resetTwoTouchTracker();
      return;
    }

    // Single finger down in Pointer Mode
    if (isPointerMode && _touchPointers.length == 1) {
      _ptrMultiTouchSeen = false;
      _ptrActiveId = e.pointer;
      _ptrDownPos = e.localPosition;
      _ptrDownMs = DateTime.now().millisecondsSinceEpoch;
      _ptrMoved = false;
      _ptrHoldReady = false;
      _ptrDragging = false;
      _cancelPtrHoldTimer();
      _ptrHoldTimer = Timer(const Duration(milliseconds: 300), () {
        if (mounted && _ptrActiveId == e.pointer && !_ptrMoved) {
          _ptrHoldReady = true;
        }
      });
    }
  }

  void _onRawTouchMove(PointerMoveEvent e) {
    if (!isMobile || e.kind != PointerDeviceKind.touch) return;
    if (!_touchPointers.containsKey(e.pointer)) return;
    _touchPointers[e.pointer] = e.localPosition;

    if (_touchPointers.length == 1 && isPointerMode && _ptrActiveId == e.pointer) {
      if (!_ptrMoved && (e.localPosition - _ptrDownPos).distance > 8.0) {
        _ptrMoved = true;
        _cancelPtrHoldTimer();
        if (_ptrHoldReady && !_ptrDragging) {
          _ptrDragging = true;
          if (!inputModel.isRelativeMouseModeSupported) {
            ffi.cursorModel.ensureCursorInitialized();
            final cur = ffi.cursorModel.offset;
            inputModel.moveMouse(cur.dx, cur.dy);
          }
          inputModel.sendMouse('down', MouseButtons.left);
        }
      }
      if (_ptrMoved) {
        _movePointerByDelta(e.localDelta);
      }
      return;
    }

    if (_touchPointers.length != 2) return;

    final pts = _touchPointers.values.toList();
    final dist = (pts[0] - pts[1]).distance;
    final center = (pts[0] + pts[1]) / 2.0;
    final initDist = _twoTouchInitialDist ?? dist;
    final initCenter = _twoTouchInitialCenter ?? center;
    final lastCenter = _twoTouchLastCenter ?? center;

    final ratio = initDist > 1.0 ? dist / initDist : 1.0;
    if ((center - initCenter).distance > 12.0 || (ratio - 1.0).abs() > 0.14) {
      _twoTouchMoved = true;
    }

    if (_twoTouchAction == 'none') {
      if ((ratio - 1.0).abs() > 0.16) {
        _twoTouchAction = 'scale';
      } else if ((center - initCenter).distance > 12.0 &&
          !ffi.ffiModel.isPeerAndroid) {
        _twoTouchAction = 'scroll';
      }
    }

    if (_twoTouchAction == 'scroll') {
      final dy = center.dy - lastCenter.dy;
      _twoTouchScrollAccum += dy / 8.0;
      if (_twoTouchScrollAccum >= 1.0) {
        final steps = _twoTouchScrollAccum.floor();
        _twoTouchScrollAccum -= steps;
        for (var i = 0; i < steps; i++) {
          inputModel.scroll(1);
        }
      } else if (_twoTouchScrollAccum <= -1.0) {
        final steps = (-_twoTouchScrollAccum).floor();
        _twoTouchScrollAccum += steps;
        for (var i = 0; i < steps; i++) {
          inputModel.scroll(-1);
        }
      }
    }
    _twoTouchLastCenter = center;
  }

  void _onRawTouchUpOrCancel(int pointer, {required bool isCancel}) {
    final wasTwo = _touchPointers.length == 2;
    final twoDownMs = _twoTouchDownMs;
    final twoMoved = _twoTouchMoved;

    if (_touchPointers.remove(pointer) != null) {
      if (isPointerMode &&
          !isCancel &&
          wasTwo &&
          !twoMoved &&
          (DateTime.now().millisecondsSinceEpoch - twoDownMs) < 300) {
        _tapAtCurrentPointer(MouseButtons.right);
      }

      if (isPointerMode && _ptrActiveId == pointer) {
        _cancelPtrHoldTimer();
        if (_ptrDragging) {
          _ptrDragging = false;
          inputModel.sendMouse('up', MouseButtons.left);
        } else if (!isCancel && !_ptrMultiTouchSeen && !_ptrMoved) {
          final elapsed = DateTime.now().millisecondsSinceEpoch - _ptrDownMs;
          if (_ptrHoldReady || elapsed >= 380) {
            _tapAtCurrentPointer(MouseButtons.right);
          } else {
            _tapAtCurrentPointer(MouseButtons.left);
          }
        }
        _ptrActiveId = null;
        _ptrHoldReady = false;
        _ptrMoved = false;
      }

      if (_touchPointers.length != 2) {
        _resetTwoTouchTracker();
      }
      if (_touchPointers.isEmpty) {
        _ptrMultiTouchSeen = false;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _onRawTouchDown,
      onPointerMove: _onRawTouchMove,
      onPointerUp: (e) => _onRawTouchUpOrCancel(e.pointer, isCancel: false),
      onPointerCancel: (e) => _onRawTouchUpOrCancel(e.pointer, isCancel: true),
      child: RawGestureDetector(
        child: widget.child,
        gestures: makeGestures(context),
      ),
    );
  }

  bool isNotTouchBasedDevice() {
    return !kTouchBasedDeviceKinds.contains(lastDeviceKind);
  }

  // Mobile, mouse mode.
  // Check if should block the mouse tap event (`_lastTapDownPositionForMouseMode`).
  bool shouldBlockMouseModeEvent() {
    return _lastTapDownPositionForMouseMode != null &&
        ffi.cursorModel.shouldBlock(_lastTapDownPositionForMouseMode!.dx,
            _lastTapDownPositionForMouseMode!.dy);
  }

  onTapDown(TapDownDetails d) async {
    if (isPointerMode) return;
    lastDeviceKind = d.kind;
    _lastTapDownGlobalPosition = d.globalPosition;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      _lastPosOfDoubleTapDown = d.localPosition;
      // Desktop or mobile "Touch mode"
      _lastTapDownDetails = d;
    } else {
      _lastTapDownPositionForMouseMode = d.localPosition;
    }
  }

  onTapUp(TapUpDetails d) async {
    if (isPointerMode) return;
    final TapDownDetails? lastTapDownDetails = _lastTapDownDetails;
    _lastTapDownDetails = null;
    if (isNotTouchBasedDevice()) {
      return;
    }
    // Filter duplicate touch tap events on iOS (Magic Mouse issue).
    if (inputModel.shouldIgnoreTouchTap(d.globalPosition)) {
      return;
    }
    if (handleTouch) {
      final isMoved =
          await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
      if (isMoved) {
        // If pan already handled 'down', don't send it again.
        if (lastTapDownDetails != null && !_touchModePanStarted) {
          await inputModel.tapDown(MouseButtons.left);
        }
        await inputModel.tapUp(MouseButtons.left);
      }
    }
  }

  onTap() async {
    if (isPointerMode) return;
    if (isNotTouchBasedDevice()) {
      return;
    }
    // Filter duplicate touch tap events on iOS (Magic Mouse issue).
    final lastPos = _lastTapDownGlobalPosition;
    if (lastPos != null && inputModel.shouldIgnoreTouchTap(lastPos)) {
      return;
    }
    if (!handleTouch) {
      // Cannot use `_lastTapDownDetails` because Flutter calls `onTapUp` before `onTap`, clearing the cached details.
      // Using `_lastTapDownPositionForMouseMode` instead.
      if (shouldBlockMouseModeEvent()) {
        return;
      }
      // Mobile, "Mouse mode"
      await inputModel.tap(MouseButtons.left);
    }
  }

  onDoubleTapDown(TapDownDetails d) async {
    if (isPointerMode) return;
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      _lastPosOfDoubleTapDown = d.localPosition;
      await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
    } else {
      _lastTapDownPositionForMouseMode = d.localPosition;
    }
  }

  onDoubleTap() async {
    if (isPointerMode) return;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (ffiModel.touchMode && ffi.cursorModel.lastIsBlocked) {
      return;
    }
    if (handleTouch &&
        !ffi.cursorModel.isInRemoteRect(_lastPosOfDoubleTapDown)) {
      return;
    }
    // Check if the position is in a blocked area when using the mouse mode.
    if (!handleTouch) {
      if (shouldBlockMouseModeEvent()) {
        return;
      }
    }
    await inputModel.tap(MouseButtons.left);
    await inputModel.tap(MouseButtons.left);
  }

  onLongPressDown(LongPressDownDetails d) async {
    if (isPointerMode) return;
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      _lastPosOfDoubleTapDown = d.localPosition;
      _cacheLongPressPosition = d.localPosition;
      if (!ffi.cursorModel.isInRemoteRect(d.localPosition)) {
        return;
      }
      _cacheLongPressPositionTs = DateTime.now().millisecondsSinceEpoch;
      if (ffiModel.isPeerMobile) {
        await ffi.cursorModel
            .move(_cacheLongPressPosition.dx, _cacheLongPressPosition.dy);
        await inputModel.tapDown(MouseButtons.left);
      }
    } else {
      _lastTapDownPositionForMouseMode = d.localPosition;
    }
  }

  onLongPressUp() async {
    if (isPointerMode) return;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      await inputModel.tapUp(MouseButtons.left);
    }
  }

  // for mobiles
  onLongPress() async {
    if (isPointerMode) return;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!ffi.ffiModel.isPeerMobile) {
      if (handleTouch) {
        final isMoved = await ffi.cursorModel
            .move(_cacheLongPressPosition.dx, _cacheLongPressPosition.dy);
        if (!isMoved) {
          return;
        }
      } else {
        if (shouldBlockMouseModeEvent()) {
          return;
        }
      }
      await inputModel.tap(MouseButtons.right);
    } else {
      // It's better to send a message to tell the controlled device that the long press event is triggered.
      // We're now using a `TimerTask` in `InputService.kt` to decide whether to trigger the long press event.
      // It's not accurate and it's better to use the same detection logic in the controlling side.
    }
  }

  onLongPressMoveUpdate(LongPressMoveUpdateDetails d) async {
    if (!ffiModel.isPeerMobile || isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      if (!ffi.cursorModel.isInRemoteRect(d.localPosition)) {
        return;
      }
      await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
    }
  }

  onDoubleFinerTapDown(TapDownDetails d) async {
    if (isPointerMode) return;
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    _doubleFinerTapPosition = d.localPosition;
    // ignore for desktop and mobile
  }

  onDoubleFinerTap(TapDownDetails d) async {
    if (isPointerMode) return;
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }

    // mobile mouse mode or desktop touch screen
    final isMobileMouseMode = isMobile && !ffiModel.touchMode;
    // We can't use `d.localPosition` here because it's always (0, 0) on desktop.
    final isDesktopInRemoteRect = (isDesktop || isWebDesktop) &&
        ffi.cursorModel.isInRemoteRect(_doubleFinerTapPosition);
    if (isMobileMouseMode || isDesktopInRemoteRect) {
      await inputModel.tap(MouseButtons.right);
    }
  }

  onHoldDragStart(DragStartDetails d) async {
    if (isPointerMode) return;
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!handleTouch) {
      if (isSpecialHoldDragActive) return;
      await inputModel.sendMouse('down', MouseButtons.left);
    }
  }

  onHoldDragUpdate(DragUpdateDetails d) async {
    if (isPointerMode) return;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!handleTouch) {
      if (isSpecialHoldDragActive) return;
      if (isPointerMode && inputModel.isRelativeMouseModeSupported) {
        final speed = inputModel.androidCursorSpeed.value;
        await inputModel.sendPointerModeRelativeMove(
            d.delta.dx * speed, d.delta.dy * speed);
      } else {
        final delta = isPointerMode
            ? d.delta * inputModel.androidCursorSpeed.value
            : d.delta;
        await ffi.cursorModel.updatePan(delta, d.localPosition, handleTouch);
      }
    }
  }

  onHoldDragEnd(DragEndDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!handleTouch) {
      await inputModel.sendMouse('up', MouseButtons.left);
    }
  }

  onOneFingerPanStart(BuildContext context, DragStartDetails d) async {
    if (isPointerMode) return;
    final TapDownDetails? lastTapDownDetails = _lastTapDownDetails;
    _lastTapDownDetails = null;
    lastDeviceKind = d.kind ?? lastDeviceKind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      if (lastTapDownDetails != null) {
        await ffi.cursorModel.move(lastTapDownDetails.localPosition.dx,
            lastTapDownDetails.localPosition.dy);
      }
      if (ffi.cursorModel.shouldBlock(d.localPosition.dx, d.localPosition.dy)) {
        return;
      }
      if (!ffi.cursorModel.isInRemoteRect(d.localPosition)) {
        return;
      }

      _touchModePanStarted = true;
      if (isDesktop || isWebDesktop) {
        ffi.cursorModel.trySetRemoteWindowCoords();
      }

      // Workaround for the issue that the first pan event is sent a long time after the start event.
      // If the time interval between the start event and the first pan event is less than 500ms,
      // we consider to use the long press position as the start position.
      //
      // TODO: We should find a better way to send the first pan event as soon as possible.
      if (DateTime.now().millisecondsSinceEpoch - _cacheLongPressPositionTs <
          500) {
        await ffi.cursorModel
            .move(_cacheLongPressPosition.dx, _cacheLongPressPosition.dy);
      }
      // In relative mouse mode, skip mouse down - only send movement via sendMobileRelativeMouseMove
      if (!inputModel.relativeMouseMode.value) {
        await inputModel.sendMouse('down', MouseButtons.left);
      }
      await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
    } else if (isPointerMode) {
      // Full-screen pointer mode: never reset or move cursor on pan start.
    } else {
      final offset = ffi.cursorModel.offset;
      final cursorX = offset.dx;
      final cursorY = offset.dy;
      final visible =
          ffi.cursorModel.getVisibleRect().inflate(1); // extend edges
      final size = MediaQueryData.fromView(View.of(context)).size;
      if (!visible.contains(Offset(cursorX, cursorY))) {
        await ffi.cursorModel.move(size.width / 2, size.height / 2);
      }
    }
  }

  onOneFingerPanUpdate(DragUpdateDetails d) async {
    if (isPointerMode) return;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!isPointerMode &&
        ffi.cursorModel.shouldBlock(d.localPosition.dx, d.localPosition.dy)) {
      return;
    }
    if (handleTouch && !_touchModePanStarted) {
      return;
    }
    // In relative mouse mode, send delta directly without position tracking.
    if (inputModel.relativeMouseMode.value) {
      await inputModel.sendMobileRelativeMouseMove(d.delta.dx, d.delta.dy);
    } else if (isPointerMode && inputModel.isRelativeMouseModeSupported) {
      final speed = inputModel.androidCursorSpeed.value;
      await inputModel.sendPointerModeRelativeMove(
          d.delta.dx * speed, d.delta.dy * speed);
    } else {
      final delta = isPointerMode
          ? d.delta * inputModel.androidCursorSpeed.value
          : d.delta;
      await ffi.cursorModel.updatePan(delta, d.localPosition, handleTouch);
    }
  }

  onOneFingerPanEnd(DragEndDetails d) async {
    if (isPointerMode) return;
    _touchModePanStarted = false;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (isDesktop || isWebDesktop) {
      ffi.cursorModel.clearRemoteWindowCoords();
    }
    if (handleTouch) {
      // In relative mouse mode, skip mouse up - matches the skipped mouse down in onOneFingerPanStart
      if (!inputModel.relativeMouseMode.value) {
        await inputModel.sendMouse('up', MouseButtons.left);
      }
    }
  }

  // Reset `_touchModePanStarted` if the one-finger pan gesture is cancelled
  // or rejected by the gesture arena. Without this, the flag can remain
  // stuck in the "started" state and cause issues such as the Magic Mouse
  // double-click problem on iPad with magic mouse.
  onOneFingerPanCancel() {
    _touchModePanStarted = false;
  }

  // scale event (mobile canvas position locked; fast/large pinch-in resets canvas)
  onTwoFingerScaleStart(ScaleStartDetails d) {
    _lastTapDownDetails = null;
    _scale = 1.0;
    _scaleResetTriggered = false;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (isSpecialHoldDragActive) {
      // Initialize the last focal point to calculate deltas manually.
      _lastSpecialHoldDragFocalPoint = d.focalPoint;
    }
  }

  onTwoFingerScaleUpdate(ScaleUpdateDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }

    // If in special drag mode, perform a pan instead of a scale.
    if (isSpecialHoldDragActive) {
      // Calculate delta manually to avoid the jumpy behavior.
      final delta = d.focalPoint - _lastSpecialHoldDragFocalPoint;
      _lastSpecialHoldDragFocalPoint = d.focalPoint;
      await ffi.cursorModel.updatePan(delta * 2.0, d.focalPoint, handleTouch);
      return;
    }

    if ((isDesktop || isWebDesktop)) {
      if (canvasLocked) return;
      final scale = ((d.scale - _scale) * 1000).toInt();
      _scale = d.scale;

      if (scale != 0) {
        if (widget.isCamera) return;
        await bind.sessionSendPointer(
            sessionId: sessionId,
            msg: json.encode(
                PointerEventToRust(kPointerEventKindTouch, 'scale', scale)
                    .toJson()));
      }
    } else {
      // Mobile: ignore when two-finger swipe is actively scrolling wheel.
      if (_twoTouchAction == 'scroll' || _scaleResetTriggered) {
        _scale = d.scale;
        return;
      }
      if (!canvasLocked && (d.scale - 1.0).abs() > 0.14) {
        final stepRatio = _scale > 0 ? d.scale / _scale : 1.0;
        // Fast or large pinch-shrink triggers full canvas reset.
        if (d.scale < 0.72 || stepRatio < 0.84) {
          _scaleResetTriggered = true;
          _scale = d.scale;
          ffi.canvasModel.reset();
          showToast('已重置画布');
          return;
        }
        ffi.canvasModel.updateScale(stepRatio, d.focalPoint);
      }
      _scale = d.scale;
    }
  }

  onTwoFingerScaleEnd(ScaleEndDetails d) async {
    final wasReset = _scaleResetTriggered;
    _scaleResetTriggered = false;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if ((isDesktop || isWebDesktop)) {
      if (widget.isCamera) return;
      await bind.sessionSendPointer(
          sessionId: sessionId,
          msg: json.encode(
              PointerEventToRust(kPointerEventKindTouch, 'scale', 0).toJson()));
    } else {
      // mobile
      _scale = 1;
      if (!wasReset &&
          !canvasLocked &&
          d.pointerCount == 0 &&
          _twoTouchAction == 'scale') {
        final mins = ffi.imageModel.minScale;
        if ((ffi.canvasModel.scale - mins).abs() < 0.03) {
          ffi.canvasModel.reset();
        }
      }
    }
  }

  get onHoldDragCancel => null;
  get onThreeFingerVerticalDragUpdate => ffi.ffiModel.isPeerAndroid
      ? null
      : (d) {
          _mouseScrollIntegral += d.delta.dy / 4;
          if (_mouseScrollIntegral > 1) {
            inputModel.scroll(1);
            _mouseScrollIntegral = 0;
          } else if (_mouseScrollIntegral < -1) {
            inputModel.scroll(-1);
            _mouseScrollIntegral = 0;
          }
        };

  makeGestures(BuildContext context) {
    return <Type, GestureRecognizerFactory>{
      // Official
      TapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
              () => TapGestureRecognizer(), (instance) {
        instance
          ..onTapDown = onTapDown
          ..onTapUp = onTapUp
          ..onTap = onTap;
      }),
      DoubleTapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<DoubleTapGestureRecognizer>(
              () => DoubleTapGestureRecognizer(), (instance) {
        instance
          ..onDoubleTapDown = onDoubleTapDown
          ..onDoubleTap = onDoubleTap;
      }),
      LongPressGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
              () => LongPressGestureRecognizer(), (instance) {
        instance
          ..onLongPressDown = onLongPressDown
          ..onLongPressUp = onLongPressUp
          ..onLongPress = onLongPress
          ..onLongPressMoveUpdate = onLongPressMoveUpdate;
      }),
      // Customized
      HoldTapMoveGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<HoldTapMoveGestureRecognizer>(
              () => HoldTapMoveGestureRecognizer(),
              (instance) => instance
                ..onHoldDragStart = onHoldDragStart
                ..onHoldDragUpdate = onHoldDragUpdate
                ..onHoldDragCancel = onHoldDragCancel
                ..onHoldDragEnd = onHoldDragEnd),
      DoubleFinerTapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<DoubleFinerTapGestureRecognizer>(
              () => DoubleFinerTapGestureRecognizer(), (instance) {
        instance
          ..onDoubleFinerTap = onDoubleFinerTap
          ..onDoubleFinerTapDown = onDoubleFinerTapDown;
      }),
      CustomTouchGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<CustomTouchGestureRecognizer>(
              () => CustomTouchGestureRecognizer(), (instance) {
        instance.onOneFingerPanStart =
            (DragStartDetails d) => onOneFingerPanStart(context, d);
        instance
          ..onOneFingerPanUpdate = onOneFingerPanUpdate
          ..onOneFingerPanEnd = onOneFingerPanEnd
          ..onOneFingerPanCancel = onOneFingerPanCancel
          ..onTwoFingerScaleStart = onTwoFingerScaleStart
          ..onTwoFingerScaleUpdate = onTwoFingerScaleUpdate
          ..onTwoFingerScaleEnd = onTwoFingerScaleEnd
          ..onThreeFingerVerticalDragUpdate = onThreeFingerVerticalDragUpdate;
      }),
    };
  }
}

class RawPointerMouseRegion extends StatelessWidget {
  final InputModel inputModel;
  final Widget child;
  final MouseCursor? cursor;
  final PointerEnterEventListener? onEnter;
  final PointerExitEventListener? onExit;
  final PointerDownEventListener? onPointerDown;
  final PointerUpEventListener? onPointerUp;

  RawPointerMouseRegion({
    this.onEnter,
    this.onExit,
    this.cursor,
    this.onPointerDown,
    this.onPointerUp,
    required this.inputModel,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerHover: inputModel.onPointHoverImage,
      onPointerDown: (evt) {
        onPointerDown?.call(evt);
        inputModel.onPointDownImage(evt);
      },
      onPointerUp: (evt) {
        onPointerUp?.call(evt);
        inputModel.onPointUpImage(evt);
      },
      onPointerMove: inputModel.onPointMoveImage,
      onPointerSignal: inputModel.onPointerSignalImage,
      onPointerPanZoomStart: inputModel.onPointerPanZoomStart,
      onPointerPanZoomUpdate: inputModel.onPointerPanZoomUpdate,
      onPointerPanZoomEnd: inputModel.onPointerPanZoomEnd,
      child: MouseRegion(
        cursor: inputModel.isViewOnly
            ? MouseCursor.defer
            : (cursor ?? MouseCursor.defer),
        onEnter: onEnter,
        onExit: onExit,
        child: child,
      ),
    );
  }
}

class CameraRawPointerMouseRegion extends StatelessWidget {
  final InputModel inputModel;
  final Widget child;
  final PointerEnterEventListener? onEnter;
  final PointerExitEventListener? onExit;
  final PointerDownEventListener? onPointerDown;
  final PointerUpEventListener? onPointerUp;

  CameraRawPointerMouseRegion({
    this.onEnter,
    this.onExit,
    this.onPointerDown,
    this.onPointerUp,
    required this.inputModel,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerHover: (evt) {
        final offset = evt.position;
        double x = offset.dx;
        double y = max(0.0, offset.dy);
        inputModel.handlePointerDevicePos(
            kPointerEventKindMouse, x, y, true, kMouseEventTypeDefault);
      },
      onPointerDown: (evt) {
        onPointerDown?.call(evt);
      },
      onPointerUp: (evt) {
        onPointerUp?.call(evt);
      },
      child: MouseRegion(
        cursor: MouseCursor.defer,
        onEnter: onEnter,
        onExit: onExit,
        child: child,
      ),
    );
  }
}
