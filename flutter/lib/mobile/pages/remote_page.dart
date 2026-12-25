import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/widgets/floating_mouse.dart';
import 'package:flutter_hbb/mobile/widgets/floating_mouse_widgets.dart';
import 'package:flutter_hbb/mobile/widgets/gesture_help.dart';
import 'package:flutter_hbb/models/chat_model.dart';
import 'package:flutter_keyboard_visibility/flutter_keyboard_visibility.dart';
import 'package:flutter_svg/svg.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';

import '../../common.dart';
import '../../common/widgets/overlay.dart';
import '../../common/widgets/dialog.dart';
import '../../common/widgets/remote_input.dart';
import '../../models/input_model.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';
import '../../models/shortcut_model.dart';
import '../../utils/image.dart';
import '../widgets/dialog.dart';
import '../widgets/custom_scale_widget.dart';
import '../widgets/floating_function_keypad.dart';
import '../widgets/peer_preset_dialog.dart';

final initText = '1' * 1024;

// Workaround for Android (default input method, Microsoft SwiftKey keyboard) when using physical keyboard.
// When connecting a physical keyboard, `KeyEvent.physicalKey.usbHidUsage` are wrong is using Microsoft SwiftKey keyboard.
// https://github.com/flutter/flutter/issues/159384
// https://github.com/flutter/flutter/issues/159383
void _disableAndroidSoftKeyboard({bool? isKeyboardVisible}) {
  if (isAndroid) {
    if (isKeyboardVisible != true) {
      // `enable_soft_keyboard` will be set to `true` when clicking the keyboard icon, in `openKeyboard()`.
      gFFI.invokeMethod("enable_soft_keyboard", false);
    }
  }
}

bool handleMobileLocalKeyEvent(KeyEvent event,
    {required bool remoteFocused, required InputModel inputModel}) {
  if (event is KeyUpEvent && inputModel.isViewOnly) {
    // View-only skips normal modifier cleanup; stale physical keys would
    // otherwise look like touch selections in the input helper.
    inputModel.handleKeyUpEventModifiers(event);
  }
  if (!remoteFocused &&
      event is KeyUpEvent &&
      const [
        PhysicalKeyboardKey.controlLeft,
        PhysicalKeyboardKey.controlRight,
        PhysicalKeyboardKey.altLeft,
        PhysicalKeyboardKey.altRight,
        PhysicalKeyboardKey.shiftLeft,
        PhysicalKeyboardKey.shiftRight,
        PhysicalKeyboardKey.metaLeft,
        PhysicalKeyboardKey.metaRight,
      ].contains(event.physicalKey)) {
    // Local UI may consume key-ups while the remote input path still owns
    // the modifiers pressed before focus moved.
    inputModel.handleKeyEvent(event);
  }
  return false;
}

class RemotePage extends StatefulWidget {
  RemotePage(
      {Key? key,
      required this.id,
      this.loginMethod = '',
      this.password,
      this.isSharedPassword,
      this.forceRelay,
      this.inputOnlyMode = false})
      : super(key: key);

  final String id;
  final String loginMethod;
  final String? password;
  final bool? isSharedPassword;
  final bool? forceRelay;
  final bool inputOnlyMode;

  @override
  State<RemotePage> createState() => _RemotePageState(id);
}

class _RemotePageState extends State<RemotePage> with WidgetsBindingObserver {
  Timer? _timer;
  Timer? _barAutoHideTimer;
  bool _showBar = false;
  bool _showGestureHelp = false;

  void _cancelBarAutoHideTimer() {
    _barAutoHideTimer?.cancel();
    _barAutoHideTimer = null;
  }

  void _resetBarAutoHideTimer() {
    _cancelBarAutoHideTimer();
    if (!_showBar) return;
    _barAutoHideTimer = Timer(const Duration(seconds: 5), () {
      if (mounted && _showBar) {
        setState(() => _showBar = false);
        _syncAndroidPointerCapture();
      }
    });
  }
  String _value = '';
  Orientation? _currentOrientation;
  final _uniqueKey = UniqueKey();
  Timer? _iosKeyboardWorkaroundTimer;

  final _blockableOverlayState = BlockableOverlayState();

  final keyboardVisibilityController = KeyboardVisibilityController();
  late final StreamSubscription<bool> keyboardSubscription;
  final FocusNode _mobileFocusNode = FocusNode();
  final FocusNode _physicalFocusNode = FocusNode();
  var _showEdit = false; // use soft keyboard
  var _showFloatingKeypad = false;
  static const _pointerCaptureChannel = MethodChannel('pointer_capture');

  void _setAndroidPointerCapture(bool enabled) {
    if (!isAndroid) return;
    _pointerCaptureChannel
        .invokeMethod('set_pointer_capture', enabled)
        .catchError((_) {});
  }

  void _syncAndroidPointerCapture() {
    if (!isAndroid) return;
    final shouldCapture = mounted &&
        inputModel.desktopTakeoverMode.value &&
        !_showEdit &&
        gFFI.ffiModel.pi.isSet.value &&
        gFFI.ffiModel.waitForFirstImage.isFalse &&
        gFFI.ffiModel.keyboard &&
        !gFFI.ffiModel.viewOnly;
    _setAndroidPointerCapture(shouldCapture);
  }

  static const String _kOptDesktopTakeoverMode = 'desktop-takeover-mode';
  static const String _kOptLockCanvas = 'lock-canvas';

  Future<void> _toggleDesktopTakeover([bool? forceValue, bool silent = false]) async {
    if (!isAndroid) return;
    final next = forceValue ?? !inputModel.desktopTakeoverMode.value;
    inputModel.desktopTakeoverMode.value = next;
    bind.mainSetLocalOption(
        key: _kOptDesktopTakeoverMode, value: next ? 'Y' : 'N');
    PeerProfileManager.updateActive(widget.id, (p) => p.desktopTakeover = next);
    if (next) {
      if (_showEdit) {
        setState(() => _showEdit = false);
        gFFI.invokeMethod("enable_soft_keyboard", false);
        _mobileFocusNode.unfocus();
      }
      gFFI.cursorModel.ensureCursorInitialized();
      _physicalFocusNode.requestFocus();
      bool a11yOpen = false;
      try {
        final res = await _pointerCaptureChannel.invokeMethod(
            'set_pointer_capture', true);
        a11yOpen = res == true;
      } catch (_) {}
      if (!silent) {
        if (a11yOpen) {
          showToast('已开启键鼠/触控板全权接管（按 Ctrl+Alt+Q 或触屏点底部图标退出）');
        } else {
          showToast(
              '已开启键鼠/触控板全权接管（按 Ctrl+Alt+Q 退出；在系统无障碍开启 RustDesk 可拦截平板 Alt+Tab）');
        }
      }
    } else {
      _setAndroidPointerCapture(false);
      if (!silent) {
        showToast('已关闭键鼠/触控板全权接管');
      }
    }
  }

  Worker? _waylandKeyboardGateWorker;
  bool _waylandKeyboardGateInitialized = false;

  InputModel get inputModel => gFFI.inputModel;
  SessionID get sessionId => gFFI.sessionId;

  final TextEditingController _textController =
      TextEditingController(text: initText);

  _RemotePageState(String id) {
    initSharedStates(id);
    gFFI.chatModel.voiceCallStatus.value = VoiceCallStatus.notStarted;
    gFFI.dialogManager.loadMobileActionsOverlayVisible();
  }

  @override
  void initState() {
    super.initState();
    gFFI.ffiModel.updateEventListener(sessionId, widget.id);
    gFFI.start(
      widget.id,
      loginMethod: widget.loginMethod,
      password: widget.password,
      isSharedPassword: widget.isSharedPassword,
      forceRelay: widget.forceRelay,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: []);
      gFFI.dialogManager
          .showLoading(translate('Connecting...'), onCancel: closeConnection);
    });
    WakelockManager.enable(_uniqueKey);
    _physicalFocusNode.requestFocus();
    HardwareKeyboard.instance.addHandler(_handleLocalKeyEvent);
    gFFI.inputModel.listenToMouse(true);
    if (isAndroid) {
      _pointerCaptureChannel.setMethodCallHandler((call) async {
        if (call.method == 'pointer_event' && call.arguments is Map) {
          await gFFI.inputModel
              .handleAndroidCapturedPointer(call.arguments as Map);
        } else if (call.method == 'takeover_changed') {
          final v = call.arguments == true;
          bind.mainSetLocalOption(
              key: _kOptDesktopTakeoverMode, value: v ? 'Y' : 'N');
          if (inputModel.desktopTakeoverMode.value != v) {
            inputModel.desktopTakeoverMode.value = v;
            showToast(v ? '已开启键鼠/触控板全权接管' : '已关闭键鼠/触控板全权接管');
          }
        }
      });
    }
    gFFI.qualityMonitorModel.checkShowQualityMonitor(sessionId);
    keyboardSubscription =
        keyboardVisibilityController.onChange.listen(onSoftKeyboardChanged);
    gFFI.chatModel
        .changeCurrentKey(MessageKey(widget.id, ChatModel.clientModeID));
    _blockableOverlayState.applyFfi(gFFI);
    gFFI.imageModel.addCallbackOnFirstImage((String peerId) {
      gFFI.recordingModel
          .updateStatus(bind.sessionGetIsRecording(sessionId: gFFI.sessionId));
      if (gFFI.recordingModel.start) {
        showToast(translate('Automatically record outgoing sessions'));
      }
      _disableAndroidSoftKeyboard(
          isKeyboardVisible: keyboardVisibilityController.isVisible);
      // Seed shortcut action callbacks once the session is ready, so that
      // global keyboard shortcuts work even if the user never opens the
      // toolbar menu. The returned list is intentionally discarded — the
      // side effect of registering callbacks (inside toolbarControls) is
      // what we want here.
      if (mounted) {
        toolbarControls(context, widget.id, gFFI);
        // Mobile has no DesktopTabController, so tab-switch shortcuts will
        // log a no-handler debug line if a user binds one.
        registerSessionShortcutActions(gFFI);
        _registerMobileChatShortcut();
        registerToolbarShortcuts(context, widget.id, gFFI);
        _syncAndroidPointerCapture();
        if (isAndroid && widget.inputOnlyMode) {
          final curMute = bind.sessionGetToggleOptionSync(
              sessionId: gFFI.sessionId, arg: 'disable-audio');
          if (!curMute) {
            bind.sessionToggleOption(
                sessionId: gFFI.sessionId, value: 'disable-audio');
          }
          bind.sessionSetCustomFps(sessionId: gFFI.sessionId, fps: 1);
          bind.sessionSetCustomImageQuality(
              sessionId: gFFI.sessionId, value: 1);
          final curCursor = bind.sessionGetToggleOptionSync(
              sessionId: gFFI.sessionId, arg: 'show-remote-cursor');
          if (!curCursor) {
            bind.sessionToggleOption(
                sessionId: gFFI.sessionId, value: 'show-remote-cursor');
            ShowRemoteCursorState.find(widget.id).value = true;
          }
          gFFI.ffiModel
              .setTouchAndPointerMode(touchMode: false, pointerMode: true);
          if (!gFFI.ffiModel.viewOnly && gFFI.ffiModel.keyboard) {
            Timer(const Duration(milliseconds: 250), () {
              if (mounted && !gFFI.closed) {
                _toggleDesktopTakeover(true, true);
              }
            });
          }
          showToast('纯输入接管模式已就绪（无画面低耗）');
        } else if (isAndroid) {
          final peerPreset = PeerProfileManager.load(
              PeerProfileManager.getActiveProfileKey(widget.id));

          // Ensure remote audio is enabled unless explicitly muted in preset
          final wantMute = peerPreset.muteAudio ?? false;
          final curMute = bind.sessionGetToggleOptionSync(
              sessionId: gFFI.sessionId, arg: 'disable-audio');
          if (curMute != wantMute) {
            bind.sessionToggleOption(
                sessionId: gFFI.sessionId, value: 'disable-audio');
          }

          if (peerPreset.viewStyle.isNotEmpty) {
            bind.sessionSetViewStyle(
                sessionId: gFFI.sessionId, value: peerPreset.viewStyle);
            gFFI.canvasModel.updateViewStyle();
          }
          if (peerPreset.imageQuality.isNotEmpty) {
            bind.sessionSetImageQuality(
                sessionId: gFFI.sessionId, value: peerPreset.imageQuality);
          }
          if (peerPreset.codec.isNotEmpty) {
            bind
                .sessionPeerOption(
                    sessionId: gFFI.sessionId,
                    name: kOptionCodecPreference,
                    value: peerPreset.codec)
                .then((_) =>
                    bind.sessionChangePreferCodec(sessionId: gFFI.sessionId));
          }
          if (peerPreset.showRemoteCursor != null) {
            final curCursor = bind.sessionGetToggleOptionSync(
                sessionId: gFFI.sessionId, arg: 'show-remote-cursor');
            if (curCursor != peerPreset.showRemoteCursor) {
              bind.sessionToggleOption(
                  sessionId: gFFI.sessionId, value: 'show-remote-cursor');
              ShowRemoteCursorState.find(widget.id).value =
                  peerPreset.showRemoteCursor!;
            }
          }

          if (peerPreset.inputMode == 'pointer') {
            gFFI.ffiModel
                .setTouchAndPointerMode(touchMode: false, pointerMode: true);
          } else if (peerPreset.inputMode == 'touch') {
            gFFI.ffiModel
                .setTouchAndPointerMode(touchMode: true, pointerMode: false);
          } else if (peerPreset.inputMode == 'mouse') {
            gFFI.ffiModel
                .setTouchAndPointerMode(touchMode: false, pointerMode: false);
          }

          final wantLock = peerPreset.lockCanvas ??
              (bind.mainGetLocalOption(key: _kOptLockCanvas) == 'Y');
          if (wantLock) {
            gFFI.canvasModel.setLocked(true);
          }

          final wantTakeover = peerPreset.desktopTakeover ??
              (bind.mainGetLocalOption(key: _kOptDesktopTakeoverMode) == 'Y');
          if (wantTakeover &&
              !gFFI.ffiModel.viewOnly &&
              gFFI.ffiModel.keyboard) {
            Timer(const Duration(milliseconds: 250), () {
              if (mounted && !gFFI.closed) {
                _toggleDesktopTakeover(true, true);
              }
            });
          }

          final wantVirtualOnly =
              peerPreset.virtualDisplayOnly ?? isAutoVirtualDisplayOnlyEnabled();
          bool triggeredVirtualOnly = false;
          if (wantVirtualOnly &&
              !gFFI.ffiModel.viewOnly &&
              gFFI.ffiModel.pi.features.privacyMode &&
              supportsVirtualDisplayOnly(gFFI) &&
              PrivacyModeState.find(widget.id).isEmpty) {
            triggeredVirtualOnly = true;
            Timer(const Duration(milliseconds: 300), () {
              if (!mounted || gFFI.closed) return;
              if (PrivacyModeState.find(widget.id).isEmpty) {
                togglePrivacyModeTime = DateTime.now();
                bind.sessionTogglePrivacyMode(
                  sessionId: gFFI.sessionId,
                  implKey: kPrivacyModeImplVirtualDisplay,
                  on: true,
                );
                showToast('已自动开启「仅在虚拟显示器显示」');
              }
            });
          }

          final presetW = peerPreset.resWidth;
          final presetH = peerPreset.resHeight;
          if (presetW != null && presetH != null) {
            Timer(Duration(milliseconds: triggeredVirtualOnly ? 2800 : 350),
                () {
              if (mounted && !gFFI.closed) {
                applyFollowClientResolution(gFFI,
                    width: presetW, height: presetH, autoMode: true);
              }
            });
          } else if (isAutoFollowClientResolutionEnabled()) {
            Timer(Duration(milliseconds: triggeredVirtualOnly ? 2800 : 350),
                () {
              if (mounted && !gFFI.closed) {
                applyFollowClientResolution(gFFI, autoMode: true);
              }
            });
          }
        }
      }
    });
    WidgetsBinding.instance.addObserver(this);

    inputModel.keyboardInputAllowed = true;

    // Wayland sessions may use clipboard-based text input on the controlled side.
    // Require explicit user confirmation before allowing soft-keyboard and
    // clipboard-assisted text input. Physical keyboard events are not gated here.
    _waylandKeyboardGateWorker = ever(gFFI.ffiModel.pi.isSet, (bool isSet) {
      if (isSet) {
        _initWaylandKeyboardGateIfNeeded();
      }
    });
    if (gFFI.ffiModel.pi.isSet.value) {
      _initWaylandKeyboardGateIfNeeded();
    }
  }

  @override
  Future<void> dispose() async {
    inputModel.desktopTakeoverMode.value = false;
    _setAndroidPointerCapture(false);
    if (isAndroid) {
      _pointerCaptureChannel.setMethodCallHandler(null);
    }
    HardwareKeyboard.instance.removeHandler(_handleLocalKeyEvent);
    WidgetsBinding.instance.removeObserver(this);
    // Close the session up-front. `gFFI.close()` below only calls `sessionClose`
    // after several awaits (canvas save, image update, the `enable_soft_keyboard`
    // platform call), so if the app is backgrounded while this page is disposing,
    // dispose can be suspended before reaching it and the connection is never torn
    // down. The reconnect then re-attaches to the leaked session and is stuck on
    // "Connecting...". Dispatching it here makes teardown happen synchronously on
    // pop; the `sessionClose` in `gFFI.close()` becomes a no-op once removed.
    unawaited(bind.sessionClose(sessionId: sessionId));
    // https://github.com/flutter/flutter/issues/64935
    super.dispose();
    gFFI.dialogManager.hideMobileActionsOverlay(store: false);
    gFFI.inputModel.listenToMouse(false);
    gFFI.imageModel.disposeImage();
    gFFI.cursorModel.disposeImages();
    await gFFI.invokeMethod("enable_soft_keyboard", true);
    _mobileFocusNode.dispose();
    _physicalFocusNode.dispose();
    clearWaylandKeyboardPromptSuppressedForConnection(sessionId.toString());
    _waylandKeyboardGateWorker?.dispose();
    inputModel.keyboardInputAllowed = true;
    await gFFI.close();
    _timer?.cancel();
    _cancelBarAutoHideTimer();
    _iosKeyboardWorkaroundTimer?.cancel();
    gFFI.dialogManager.dismissAll();
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
        overlays: SystemUiOverlay.values);
    WakelockManager.disable(_uniqueKey);
    await keyboardSubscription.cancel();
    removeSharedStates(widget.id);
    // `on_voice_call_closed` should be called when the connection is ended.
    // The inner logic of `on_voice_call_closed` will check if the voice call is active.
    // Only one client is considered here for now.
    gFFI.chatModel.onVoiceCallClosed("End connection");
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      trySyncClipboard();
      _syncAndroidPointerCapture();
      if (isAndroid && !_showEdit) {
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: []);
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      _setAndroidPointerCapture(false);
    }
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    if (isAndroid && !_showEdit && mounted) {
      Future.delayed(const Duration(milliseconds: 120), () {
        if (mounted && !_showEdit) {
          SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: []);
        }
      });
    }
  }

  // For client side
  // When swithing from other app to this app, try to sync clipboard.
  void trySyncClipboard() {
    gFFI.invokeMethod("try_sync_clipboard");
  }

  bool _shouldGateKeyboardForWayland() {
    if (!(isAndroid || isIOS)) return false;
    final pi = gFFI.ffiModel.pi;
    return pi.platform == kPeerPlatformLinux && pi.isWayland;
  }

  void _initWaylandKeyboardGateIfNeeded() {
    if (!mounted) return;
    if (_waylandKeyboardGateInitialized) return;
    if (!_shouldGateKeyboardForWayland()) return;

    _waylandKeyboardGateInitialized = true;

    final allowWaylandKeyboard =
        mainGetPeerBoolOptionSync(widget.id, kPeerOptionAllowWaylandKeyboard);
    if (!shouldShowWaylandKeyboardPrompt(
      connectionId: sessionId.toString(),
      isWaylandPeer: _shouldGateKeyboardForWayland(),
      allowWaylandKeyboardRemembered: allowWaylandKeyboard,
    )) {
      inputModel.keyboardInputAllowed = true;
      return;
    }

    inputModel.keyboardInputAllowed = false;

    // Ensure soft keyboard is not active before user confirms.
    _showEdit = false;
    gFFI.invokeMethod("enable_soft_keyboard", false);
    _mobileFocusNode.unfocus();
    _physicalFocusNode.requestFocus();
    setState(() {});
  }

  // to-do: It should be better to use transparent color instead of the bgColor.
  // But for now, the transparent color will cause the canvas to be white.
  // I'm sure that the white color is caused by the Overlay widget in BlockableOverlay.
  // But I don't know why and how to fix it.
  Widget emptyOverlay(Color bgColor) => BlockableOverlay(
        /// the Overlay key will be set with _blockableOverlayState in BlockableOverlay
        /// see override build() in [BlockableOverlay]
        state: _blockableOverlayState,
        underlying: Container(
          color: bgColor,
        ),
      );

  void onSoftKeyboardChanged(bool visible) {
    if (!visible) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: []);
      // [pi.version.isNotEmpty] -> check ready or not, avoid login without soft-keyboard
      if (gFFI.chatModel.chatWindowOverlayEntry == null &&
          gFFI.ffiModel.pi.version.isNotEmpty) {
        gFFI.invokeMethod("enable_soft_keyboard", false);
      }

      // Workaround for iOS: physical keyboard input fails after virtual keyboard is hidden
      // https://github.com/flutter/flutter/issues/39900
      // https://github.com/rustdesk/rustdesk/discussions/11843#discussioncomment-13499698 - Virtual keyboard issue
      if (isIOS) {
        _iosKeyboardWorkaroundTimer?.cancel();
        _iosKeyboardWorkaroundTimer = Timer(Duration(milliseconds: 100), () {
          if (!mounted || gFFI.chatModel.inputNode.hasFocus) return;
          _physicalFocusNode.unfocus();
          _iosKeyboardWorkaroundTimer = Timer(Duration(milliseconds: 50), () {
            if (!mounted || gFFI.chatModel.inputNode.hasFocus) return;
            _physicalFocusNode.requestFocus();
          });
        });
      }
    } else {
      _iosKeyboardWorkaroundTimer?.cancel();
      _iosKeyboardWorkaroundTimer = null;
      _timer?.cancel();
      _timer = Timer(kMobileDelaySoftKeyboardFocus, () {
        _mobileFocusNode.requestFocus();
      });
    }
    // update for Scaffold
    setState(() {});
  }

  void _handleIOSSoftKeyboardInput(String newValue) {
    var oldValue = _value;
    _value = newValue;
    var i = newValue.length - 1;
    for (; i >= 0 && newValue[i] != '1'; --i) {}
    var j = oldValue.length - 1;
    for (; j >= 0 && oldValue[j] != '1'; --j) {}
    if (i < j) j = i;
    var subNewValue = newValue.substring(j + 1);
    var subOldValue = oldValue.substring(j + 1);

    // get common prefix of subNewValue and subOldValue
    var common = 0;
    for (;
        common < subOldValue.length &&
            common < subNewValue.length &&
            subNewValue[common] == subOldValue[common];
        ++common) {}

    // get newStr from subNewValue
    var newStr = "";
    if (subNewValue.length > common) {
      newStr = subNewValue.substring(common);
    }

    // Set the value to the old value and early return if is still composing. (1 && 2)
    // 1. The composing range is valid
    // 2. The new string is shorter than the composing range.
    if (_textController.value.isComposingRangeValid) {
      final composingLength = _textController.value.composing.end -
          _textController.value.composing.start;
      if (composingLength > newStr.length) {
        _value = oldValue;
        return;
      }
    }

    // Delete the different part in the old value.
    for (i = 0; i < subOldValue.length - common; ++i) {
      inputModel.inputKey('VK_BACK');
    }

    // Input the new string.
    if (newStr.length > 1) {
      bind.sessionInputString(sessionId: sessionId, value: newStr);
    } else {
      inputChar(newStr);
    }
  }

  void _handleNonIOSSoftKeyboardInput(String newValue) {
    var oldValue = _value;
    _value = newValue;
    if (oldValue.isNotEmpty &&
        newValue.isNotEmpty &&
        oldValue[0] == '1' &&
        newValue[0] != '1') {
      // clipboard
      oldValue = '';
    }
    // This length-only diff assumes the IME appends at the end. If an IME
    // leaves the caret inside paired punctuation, later insertions can replay
    // the closing symbol: "()" -> "(a)" sends ")" instead of "a". This is a
    // client text-diff issue, independent of the host keyboard layout.
    if (newValue.length == oldValue.length) {
      // ?
    } else if (newValue.length < oldValue.length) {
      final char = 'VK_BACK';
      inputModel.inputKey(char);
    } else {
      final content = newValue.substring(oldValue.length);
      if (content.length > 1) {
        if (oldValue != '' &&
            content.length == 2 &&
            (content == '""' ||
                content == '()' ||
                content == '[]' ||
                content == '<>' ||
                content == "{}" ||
                content == '”“' ||
                content == '《》' ||
                content == '（）' ||
                content == '【】')) {
          // can not only input content[0], because when input ], [ are also auo insert, which cause ] never be input
          bind.sessionInputString(sessionId: sessionId, value: content);
          _openKeyboardUnlocked();
          return;
        }
        bind.sessionInputString(sessionId: sessionId, value: content);
      } else {
        inputChar(content);
      }
    }
  }

  // handle mobile virtual keyboard
  void handleSoftKeyboardInput(String newValue) {
    if (!inputModel.keyboardInputAllowed) {
      return;
    }
    if (isIOS) {
      _handleIOSSoftKeyboardInput(newValue);
    } else {
      _handleNonIOSSoftKeyboardInput(newValue);
    }
  }

  void inputChar(String char) {
    if (!inputModel.keyboardInputAllowed) {
      return;
    }
    if (char == '\n') {
      char = 'VK_RETURN';
    } else if (char == ' ') {
      char = 'VK_SPACE';
    }
    inputModel.inputKey(char);
  }

  void openKeyboard() {
    if (isAndroid) {
      if (_showFloatingKeypad) {
        setState(() => _showFloatingKeypad = false);
        _openSystemKeyboard();
        return;
      }
      if (_showEdit) {
        _disableAndroidSoftKeyboard();
        return;
      }
      _openSystemKeyboard();
      return;
    }
    _openSystemKeyboard();
  }

  void _openSystemKeyboard() {
    final allowWaylandKeyboard =
        mainGetPeerBoolOptionSync(widget.id, kPeerOptionAllowWaylandKeyboard);
    if (shouldShowWaylandKeyboardPrompt(
      connectionId: sessionId.toString(),
      isWaylandPeer: _shouldGateKeyboardForWayland(),
      allowWaylandKeyboardRemembered: allowWaylandKeyboard,
    )) {
      inputModel.keyboardInputAllowed = false;
      showWaylandKeyboardInputWarningDialog(
        id: widget.id,
        connectionId: sessionId.toString(),
        ffi: gFFI,
        onEnable: () async {
          _openKeyboardUnlocked();
        },
      );
      return;
    }
    _openKeyboardUnlocked();
  }

  void _openKeyboardUnlocked() {
    inputModel.keyboardInputAllowed = true;
    gFFI.invokeMethod("enable_soft_keyboard", true);
    // destroy first, so that our _value trick can work
    _value = initText;
    _textController.text = _value;
    setState(() => _showEdit = false);
    _timer?.cancel();
    _timer = Timer(kMobileDelaySoftKeyboard, () {
      // show now, and sleep a while to requestFocus to
      // make sure edit ready, so that keyboard won't show/hide/show/hide happen
      setState(() => _showEdit = true);
      _timer?.cancel();
      _timer = Timer(kMobileDelaySoftKeyboardFocus, () {
        _mobileFocusNode.requestFocus();
      });
    });
  }

  Widget _bottomWidget() => _showGestureHelp
      ? getGestureHelp()
      : (_showBar && gFFI.ffiModel.pi.displays.isNotEmpty
          ? getBottomAppBar()
          : Offstage());

  @override
  Widget build(BuildContext context) {
    final keyboardIsVisible =
        keyboardVisibilityController.isVisible && _showEdit;
    final showActionButton = !_showBar || keyboardIsVisible || _showGestureHelp;

    return WillPopScope(
      onWillPop: () async {
        clientClose(sessionId, gFFI);
        return false;
      },
      child: Scaffold(
          extendBody: true,
          // workaround for https://github.com/rustdesk/rustdesk/issues/3131
          floatingActionButtonLocation: keyboardIsVisible
              ? FABLocation(FloatingActionButtonLocation.endFloat, 0, -35)
              : null,
          floatingActionButton: !showActionButton
              ? null
              : Obx(() => FloatingActionButton(
                    mini: !keyboardIsVisible,
                    elevation: 2,
                    highlightElevation: 4,
                    shape: CircleBorder(
                      side: BorderSide(
                        color: inputModel.desktopTakeoverMode.value
                            ? Colors.amberAccent.withOpacity(0.75)
                            : Colors.white.withOpacity(0.18),
                        width: 1.0,
                      ),
                    ),
                    child: Icon(
                      (keyboardIsVisible || _showGestureHelp)
                          ? Icons.expand_more
                          : Icons.expand_less,
                      color: inputModel.desktopTakeoverMode.value
                          ? Colors.amberAccent
                          : Colors.white.withOpacity(0.85),
                    ),
                    backgroundColor: const Color(0x991A1A1E),
                    onPressed: () {
                      setState(() {
                        if (keyboardIsVisible) {
                          _showEdit = false;
                          gFFI.invokeMethod("enable_soft_keyboard", false);
                          _mobileFocusNode.unfocus();
                          _physicalFocusNode.requestFocus();
                        } else if (_showGestureHelp) {
                          _showGestureHelp = false;
                        } else {
                          _showBar = !_showBar;
                        }
                      });
                      if (_showBar) {
                        _resetBarAutoHideTimer();
                      } else {
                        _cancelBarAutoHideTimer();
                      }
                      _syncAndroidPointerCapture();
                    },
                  )),
          bottomNavigationBar: Obx(() => Stack(
                alignment: Alignment.bottomRight,
                children: [
                  gFFI.ffiModel.pi.isSet.isTrue &&
                          gFFI.ffiModel.waitForFirstImage.isTrue
                      ? emptyOverlay(MyTheme.canvasColor)
                      : () {
                          gFFI.ffiModel.tryShowAndroidActionsOverlay();
                          return Offstage();
                        }(),
                  _bottomWidget(),
                  gFFI.ffiModel.pi.isSet.isFalse
                      ? emptyOverlay(MyTheme.canvasColor)
                      : Offstage(),
                ],
              )),
          body: Obx(
            () => getRawPointerAndKeyBody(Overlay(
              initialEntries: [
                OverlayEntry(builder: (context) {
                  return Container(
                    color: kColorCanvas,
                    child: isWebDesktop
                        ? getBodyForDesktopWithListener()
                        : SafeArea(
                            child:
                                OrientationBuilder(builder: (ctx, orientation) {
                              if (_currentOrientation != orientation) {
                                Timer(const Duration(milliseconds: 200), () {
                                  gFFI.dialogManager
                                      .resetMobileActionsOverlay(ffi: gFFI);
                                  _currentOrientation = orientation;
                                  gFFI.canvasModel.updateViewStyle();
                                  if (isAndroid &&
                                      mounted &&
                                      isAutoFollowClientResolutionEnabled()) {
                                    applyFollowClientResolution(gFFI,
                                        autoMode: true);
                                  }
                                });
                              }
                              return Container(
                                color: MyTheme.canvasColor,
                                child: RawTouchGestureDetectorRegion(
                                  child: getBodyForMobile(),
                                  ffi: gFFI,
                                ),
                              );
                            }),
                          ),
                  );
                })
              ],
            )),
          )),
    );
  }

  bool _handleLocalKeyEvent(KeyEvent event) {
    if (isAndroid &&
        inputModel.desktopTakeoverMode.value &&
        !_physicalFocusNode.hasPrimaryFocus) {
      inputModel.handleKeyEvent(event);
      return true;
    }
    return handleMobileLocalKeyEvent(event,
        remoteFocused: _physicalFocusNode.hasPrimaryFocus,
        inputModel: inputModel);
  }

  Widget getRawPointerAndKeyBody(Widget child) {
    final ffiModel = Provider.of<FfiModel>(context);
    return RawPointerMouseRegion(
      cursor: ffiModel.keyboard ? SystemMouseCursors.none : MouseCursor.defer,
      inputModel: inputModel,
      // Disable RawKeyFocusScope before the connecting is established.
      // The "Delete" key on the soft keyboard may be grabbed when inputting the password dialog.
      child: gFFI.ffiModel.pi.isSet.isTrue
          ? RawKeyFocusScope(
              focusNode: _physicalFocusNode,
              inputModel: inputModel,
              child: child)
          : child,
    );
  }

  Widget getBottomAppBar() {
    final ffiModel = Provider.of<FfiModel>(context);
    final buttons = <Widget>[
          IconButton(
            color: Colors.white.withOpacity(0.9),
            icon: Icon(Icons.clear),
            onPressed: () {
              _cancelBarAutoHideTimer();
              clientClose(sessionId, gFFI);
            },
          ),
          IconButton(
            color: Colors.white.withOpacity(0.9),
            icon: Icon(Icons.tv),
            onPressed: () {
              _resetBarAutoHideTimer();
              setState(() => _showEdit = false);
              showOptions(context, widget.id, gFFI.dialogManager);
            },
          ),
        ] +
        (isWebDesktop || ffiModel.viewOnly || !ffiModel.keyboard
            ? []
            : gFFI.ffiModel.isPeerAndroid
                ? [
                    IconButton(
                        color: Colors.white.withOpacity(0.9),
                        icon: Icon(Icons.keyboard),
                        onPressed: () {
                          _resetBarAutoHideTimer();
                          openKeyboard();
                        }),
                    IconButton(
                      color: Colors.white.withOpacity(0.9),
                      icon: const Icon(Icons.build),
                      onPressed: () {
                        _resetBarAutoHideTimer();
                        gFFI.dialogManager
                            .toggleMobileActionsOverlay(ffi: gFFI);
                      },
                    ),
                  ]
                : [
                    IconButton(
                        color: Colors.white.withOpacity(0.9),
                        icon: Icon(Icons.keyboard),
                        onPressed: () {
                          _resetBarAutoHideTimer();
                          openKeyboard();
                        }),
                    IconButton(
                      color: Colors.white.withOpacity(0.9),
                      icon: Icon(gFFI.ffiModel.touchMode
                          ? Icons.touch_app
                          : (gFFI.ffiModel.pointerMode
                              ? Icons.ads_click
                              : Icons.mouse)),
                      onPressed: () {
                        _cancelBarAutoHideTimer();
                        setState(() => _showGestureHelp = !_showGestureHelp);
                      },
                    ),
                    if (isAndroid)
                      Obx(() => IconButton(
                            color: inputModel.desktopTakeoverMode.value
                                ? Colors.amberAccent
                                : Colors.white.withOpacity(0.9),
                            tooltip: '键鼠/触控板全权接管 (Ctrl+Alt+Q)',
                            icon: Icon(inputModel.desktopTakeoverMode.value
                                ? Icons.desktop_windows
                                : Icons.desktop_windows_outlined),
                            onPressed: () {
                              _resetBarAutoHideTimer();
                              _toggleDesktopTakeover();
                            },
                          )),
                  ]) +
        (isWeb
            ? []
            : <Widget>[
                futureBuilder(
                    future: gFFI.invokeMethod(
                        "get_value", "KEY_IS_SUPPORT_VOICE_CALL"),
                    hasData: (isSupportVoiceCall) => IconButton(
                          color: Colors.white.withOpacity(0.9),
                          icon: isAndroid && isSupportVoiceCall
                              ? SvgPicture.asset('assets/chat.svg',
                                  width: 20,
                                  height: 20,
                                  colorFilter: ColorFilter.mode(
                                      Colors.white.withOpacity(0.9),
                                      BlendMode.srcIn))
                              : Icon(Icons.message),
                          onPressed: () {
                            _resetBarAutoHideTimer();
                            isAndroid && isSupportVoiceCall
                                ? showChatOptions(widget.id)
                                : onPressedTextChat(widget.id);
                          },
                        ))
              ]) +
        [
          IconButton(
            color: Colors.white.withOpacity(0.9),
            icon: Icon(Icons.more_vert),
            onPressed: () {
              _resetBarAutoHideTimer();
              setState(() => _showEdit = false);
              showActions(widget.id);
            },
          ),
          Obx(() => IconButton(
                color: Colors.white.withOpacity(0.75),
                icon: Icon(Icons.expand_more),
                onPressed: gFFI.ffiModel.waitForFirstImage.isTrue
                    ? null
                    : () {
                        _cancelBarAutoHideTimer();
                        setState(() => _showBar = false);
                        _syncAndroidPointerCapture();
                      },
              )),
        ];

    return SafeArea(
      top: false,
      child: Align(
        alignment: Alignment.bottomRight,
        heightFactor: 1.0,
        child: Padding(
          padding: const EdgeInsets.only(right: 12, bottom: 10, left: 12),
          child: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: (_) => _resetBarAutoHideTimer(),
            child: Material(
              color: Colors.transparent,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: const Color(0x991A1A1E),
                  borderRadius: BorderRadius.circular(26),
                  border: Border.all(
                    color: Colors.white.withOpacity(0.14),
                    width: 0.8,
                  ),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x40000000),
                      blurRadius: 12,
                      offset: Offset(0, 4),
                    ),
                  ],
                ),
                child: IconButtonTheme(
                  data: IconButtonThemeData(
                    style: IconButton.styleFrom(
                      padding: const EdgeInsets.all(6),
                      minimumSize: const Size(38, 38),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      iconSize: 20,
                    ),
                  ),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: buttons,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  bool get _isRemoteVirtualDisplayActive {
    final pi = gFFI.ffiModel.pi;
    final display = pi.tryGetDisplayIfNotAllDisplay(display: pi.currentDisplay);
    return (display?.isVirtualDisplayResolution ?? false) ||
        pi.amyuniVirtualDisplayCount > 0 ||
        PrivacyModeState.find(widget.id).value ==
            kPrivacyModeImplVirtualDisplay;
  }

  bool get showCursorPaint =>
      !gFFI.ffiModel.isPeerAndroid &&
      !gFFI.canvasModel.cursorEmbedded &&
      !(isAndroid && _isRemoteVirtualDisplayActive);

  Widget _buildInputOnlyCanvas() {
    return Positioned.fill(
      child: Container(
        color: const Color(0xFF0E1014),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.touch_app_outlined,
                size: 52,
                color: Colors.white.withOpacity(0.28),
              ),
              const SizedBox(height: 12),
              Text(
                '纯输入接管模式',
                style: TextStyle(
                  color: Colors.white.withOpacity(0.75),
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '无画面低耗 · 全屏滑动控制指针 · 双指滚动 · 底部岛可切键盘',
                style: TextStyle(
                  color: Colors.white.withOpacity(0.45),
                  fontSize: 12,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget getBodyForMobile() {
    return Container(
        color: MyTheme.canvasColor,
        child: Stack(children: () {
          final paints = [
            widget.inputOnlyMode
                ? _buildInputOnlyCanvas()
                : ImagePaint(ffiModel: gFFI.ffiModel),
            Positioned(
              top: 10,
              right: 10,
              child: QualityMonitor(gFFI.qualityMonitorModel),
            ),
            if (!isAndroid)
              Obx(() {
                final chatKeyboardRequested =
                    gFFI.chatModel.softKeyboardRequested.value;
                return KeyHelpTools(
                    keyboardIsVisible: keyboardVisibilityController.isVisible &&
                        (_showEdit || chatKeyboardRequested),
                    showGestureHelp: _showGestureHelp);
              }),
            SizedBox(
              width: 0,
              height: 0,
              child: !_showEdit
                  ? Container()
                  : TextFormField(
                      textInputAction: TextInputAction.newline,
                      autocorrect: false,
                      // Flutter 3.16.9 Android.
                      // `enableSuggestions` causes secure keyboard to be shown.
                      // https://github.com/flutter/flutter/issues/139143
                      // https://github.com/flutter/flutter/issues/146540
                      // enableSuggestions: false,
                      autofocus: true,
                      focusNode: _mobileFocusNode,
                      maxLines: null,
                      controller: _textController,
                      // trick way to make backspace work always
                      keyboardType: TextInputType.multiline,
                      // `onChanged` may be called depending on the input method if this widget is wrapped in
                      // `Focus(onKeyEvent: ..., child: ...)`
                      // For `Backspace` button in the soft keyboard:
                      // en/fr input method:
                      //      1. The button will not trigger `onKeyEvent` if the text field is not empty.
                      //      2. The button will trigger `onKeyEvent` if the text field is empty.
                      // ko/zh/ja input method: the button will trigger `onKeyEvent`
                      //                     and the event will not popup if `KeyEventResult.handled` is returned.
                      onChanged: handleSoftKeyboardInput,
                    ).workaroundFreezeLinuxMint(),
            ),
          ];
          paints.add(Obx(() {
            // React to virtual-display privacy mode transitions to avoid dual cursor ghosting.
            final _ = PrivacyModeState.find(widget.id).value;
            return (widget.inputOnlyMode || showCursorPaint)
                ? CursorPaint(widget.id)
                : const SizedBox.shrink();
          }));
          if (gFFI.ffiModel.touchMode) {
            paints.add(FloatingMouse(
              ffi: gFFI,
            ));
          } else {
            paints.add(FloatingMouseWidgets(
              ffi: gFFI,
            ));
          }
          if (isAndroid && _showEdit && !_showFloatingKeypad) {
            paints.add(Positioned(
              top: 28,
              left: 0,
              right: 0,
              child: Center(
                child: Material(
                  color: const Color(0xCC181B22),
                  borderRadius: BorderRadius.circular(20),
                  elevation: 4,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(20),
                    onTap: () {
                      _disableAndroidSoftKeyboard();
                      setState(() => _showFloatingKeypad = true);
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 7),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: const [
                          Icon(Icons.tune, size: 15, color: Colors.white70),
                          SizedBox(width: 6),
                          Text(
                            '切至悬浮功能键盘',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ));
          }
          if (isAndroid && _showFloatingKeypad) {
            paints.add(FloatingFunctionKeypad(
              ffi: gFFI,
              onClose: () {
                setState(() => _showFloatingKeypad = false);
              },
              onOpenSystemKeyboard: () {
                setState(() => _showFloatingKeypad = false);
                _openSystemKeyboard();
              },
            ));
          }
          return paints;
        }()));
  }

  Widget getBodyForDesktopWithListener() {
    final ffiModel = Provider.of<FfiModel>(context);
    var paints = <Widget>[ImagePaint(ffiModel: ffiModel)];
    if (showCursorPaint) {
      final cursor = bind.sessionGetToggleOptionSync(
          sessionId: sessionId, arg: 'show-remote-cursor');
      if (ffiModel.keyboard || cursor) {
        paints.add(CursorPaint(widget.id));
      }
    }
    return Container(
        color: MyTheme.canvasColor, child: Stack(children: paints));
  }

  List<TTextMenu> _getMobileActionMenus() {
    if (gFFI.ffiModel.pi.platform != kPeerPlatformAndroid ||
        !gFFI.ffiModel.keyboard) {
      return [];
    }
    final enabled = versionCmp(gFFI.ffiModel.pi.version, '1.2.7') >= 0;
    if (!enabled) return [];
    return [
      TTextMenu(
        child: Text(translate('Back')),
        onPressed: () => gFFI.inputModel.onMobileBack(),
      ),
      TTextMenu(
        child: Text(translate('Home')),
        onPressed: () => gFFI.inputModel.onMobileHome(),
      ),
      TTextMenu(
        child: Text(translate('Apps')),
        onPressed: () => gFFI.inputModel.onMobileApps(),
      ),
      TTextMenu(
        child: Text(translate('Volume up')),
        onPressed: () => gFFI.inputModel.onMobileVolumeUp(),
      ),
      TTextMenu(
        child: Text(translate('Volume down')),
        onPressed: () => gFFI.inputModel.onMobileVolumeDown(),
      ),
      TTextMenu(
        child: Text(translate('Power')),
        onPressed: () => gFFI.inputModel.onMobilePower(),
      ),
    ];
  }

  void showActions(String id) async {
    final size = MediaQuery.of(context).size;
    final x = 120.0;
    final y = size.height;
    final mobileActionMenus = _getMobileActionMenus();
    final menus = toolbarControls(context, id, gFFI);

    final List<PopupMenuEntry<int>> more = [
      ...mobileActionMenus
          .asMap()
          .entries
          .map((e) =>
              PopupMenuItem<int>(child: e.value.getChild(), value: e.key))
          .toList(),
      if (mobileActionMenus.isNotEmpty) PopupMenuDivider(),
      ...menus
          .asMap()
          .entries
          .map((e) => PopupMenuItem<int>(
              child: e.value.getChild(),
              value: e.key + mobileActionMenus.length))
          .toList(),
    ];
    () async {
      var index = await showMenu(
        context: context,
        position: RelativeRect.fromLTRB(x, y, x, y),
        items: more,
        elevation: 8,
      );
      if (index != null) {
        if (index < mobileActionMenus.length) {
          mobileActionMenus[index].onPressed?.call();
        } else if (index < mobileActionMenus.length + more.length) {
          menus[index - mobileActionMenus.length].onPressed?.call();
        }
      }
    }();
  }

  void _registerMobileChatShortcut() {
    if (!isMobile) return;
    gFFI.shortcutModel.register(kShortcutActionToggleChat,
        () => onPressedTextChat(widget.id, requestSoftKeyboard: false));
  }

  onPressedTextChat(String id, {bool requestSoftKeyboard = true}) {
    if (gFFI.chatModel.chatWindowOverlayEntry == null) {
      setState(() => _showEdit = false);
    }
    gFFI.chatModel.changeCurrentKey(MessageKey(id, ChatModel.clientModeID));
    gFFI.chatModel.toggleChatOverlay(requestSoftKeyboard: requestSoftKeyboard);
  }

  showChatOptions(String id) async {
    onPressVoiceCall() => bind.sessionRequestVoiceCall(sessionId: sessionId);
    onPressEndVoiceCall() => bind.sessionCloseVoiceCall(sessionId: sessionId);

    makeTextMenu(String label, Widget icon, VoidCallback onPressed,
            {TextStyle? labelStyle}) =>
        TTextMenu(
          child: Text(translate(label), style: labelStyle),
          trailingIcon: Transform.scale(
            scale: (isDesktop || isWebDesktop) ? 0.8 : 1,
            child: IgnorePointer(
              child: IconButton(
                onPressed: null,
                icon: icon,
              ),
            ),
          ),
          onPressed: onPressed,
        );

    final isInVoice = [
      VoiceCallStatus.waitingForResponse,
      VoiceCallStatus.connected
    ].contains(gFFI.chatModel.voiceCallStatus.value);
    final menus = [
      makeTextMenu('Text chat', Icon(Icons.message, color: MyTheme.accent),
          () => onPressedTextChat(widget.id)),
      isInVoice
          ? makeTextMenu(
              'End voice call',
              SvgPicture.asset(
                'assets/call_wait.svg',
                colorFilter:
                    ColorFilter.mode(Colors.redAccent, BlendMode.srcIn),
              ),
              onPressEndVoiceCall,
              labelStyle: TextStyle(color: Colors.redAccent))
          : makeTextMenu(
              'Voice call',
              SvgPicture.asset(
                'assets/call_wait.svg',
                colorFilter: ColorFilter.mode(MyTheme.accent, BlendMode.srcIn),
              ),
              onPressVoiceCall),
    ];

    final menuItems = menus
        .asMap()
        .entries
        .map((e) => PopupMenuItem<int>(child: e.value.getChild(), value: e.key))
        .toList();
    Future.delayed(Duration.zero, () async {
      final size = MediaQuery.of(context).size;
      final x = 120.0;
      final y = size.height;
      var index = await showMenu(
        context: context,
        position: RelativeRect.fromLTRB(x, y, x, y),
        items: menuItems,
        elevation: 8,
      );
      if (index != null && index < menus.length) {
        menus[index].onPressed?.call();
      }
    });
  }

  /// aka changeTouchMode
  BottomAppBar getGestureHelp() {
    return BottomAppBar(
        child: SingleChildScrollView(
            controller: ScrollController(),
            padding: EdgeInsets.symmetric(vertical: 10),
            child: GestureHelp(
              touchMode: gFFI.ffiModel.touchMode,
              pointerMode: gFFI.ffiModel.pointerMode,
              onTouchModeChange: (t) {
                gFFI.ffiModel.toggleTouchMode();
                final v = gFFI.ffiModel.touchMode ? 'Y' : 'N';
                bind.mainSetLocalOption(key: kOptionTouchMode, value: v);
              },
              onPointerModeChange: (touchMode, pointerMode) {
                gFFI.ffiModel.setTouchAndPointerMode(
                    touchMode: touchMode, pointerMode: pointerMode);
                if (isAndroid) {
                  PeerProfileManager.updateActive(widget.id, (p) {
                    p.inputMode =
                        touchMode ? 'touch' : (pointerMode ? 'pointer' : 'mouse');
                  });
                }
              },
              virtualMouseMode: gFFI.ffiModel.virtualMouseMode,
              inputModel: gFFI.inputModel,
            )));
  }

  // * Currently mobile does not enable map mode
  // void changePhysicalKeyboardInputMode() async {
  //   var current = await bind.sessionGetKeyboardMode(id: widget.id) ?? "legacy";
  //   gFFI.dialogManager.show((setState, close) {
  //     void setMode(String? v) async {
  //       await bind.sessionSetKeyboardMode(id: widget.id, value: v ?? "");
  //       setState(() => current = v ?? '');
  //       Future.delayed(Duration(milliseconds: 300), close);
  //     }
  //
  //     return CustomAlertDialog(
  //         title: Text(translate('Physical Keyboard Input Mode')),
  //         content: Column(mainAxisSize: MainAxisSize.min, children: [
  //           getRadio('Legacy mode', 'legacy', current, setMode),
  //           getRadio('Map mode', 'map', current, setMode),
  //         ]));
  //   }, clickMaskDismiss: true);
  // }
}

class KeyHelpTools extends StatefulWidget {
  final bool keyboardIsVisible;
  final bool showGestureHelp;

  /// need to show by external request, etc [keyboardIsVisible] or [changeTouchMode]
  bool get requestShow => keyboardIsVisible || showGestureHelp;

  KeyHelpTools(
      {required this.keyboardIsVisible, required this.showGestureHelp});

  @override
  State<KeyHelpTools> createState() => _KeyHelpToolsState();
}

class _KeyHelpToolsState extends State<KeyHelpTools> {
  var _more = true;
  var _fn = false;
  var _pin = false;
  final _keyboardVisibilityController = KeyboardVisibilityController();
  final _key = GlobalKey();

  InputModel get inputModel => gFFI.inputModel;

  Widget wrap(String text, void Function() onPressed,
      {bool? active, IconData? icon}) {
    return TextButton(
        style: TextButton.styleFrom(
          minimumSize: Size(0, 0),
          padding: EdgeInsets.symmetric(vertical: 10, horizontal: 9.75),
          //adds padding inside the button
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          //limits the touch area to the button area
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(5.0),
          ),
          backgroundColor: active == true ? MyTheme.accent80 : null,
        ),
        child: icon != null
            ? Icon(icon, size: 14, color: Colors.white)
            : Text(translate(text),
                style: TextStyle(color: Colors.white, fontSize: 11)),
        onPressed: onPressed);
  }

  _updateRect() {
    RenderObject? renderObject = _key.currentContext?.findRenderObject();
    if (renderObject == null) {
      return;
    }
    if (renderObject is RenderBox) {
      final size = renderObject.size;
      Offset pos = renderObject.localToGlobal(Offset.zero);
      gFFI.cursorModel.keyHelpToolsVisibilityChanged(
          Rect.fromLTWH(pos.dx, pos.dy, size.width, size.height),
          widget.keyboardIsVisible);
    }
  }

  @override
  Widget build(BuildContext context) {
    final keyboard = HardwareKeyboard.instance;
    // Keep touch selections visible without physical modifiers opening the bar.
    final hasTouchModifier = (inputModel.ctrl && !keyboard.isControlPressed) ||
        (inputModel.alt && !keyboard.isAltPressed) ||
        (inputModel.shift && !keyboard.isShiftPressed) ||
        (inputModel.command && !keyboard.isMetaPressed);
    if (!_pin && !hasTouchModifier && !widget.requestShow) {
      gFFI.cursorModel
          .keyHelpToolsVisibilityChanged(null, widget.keyboardIsVisible);
      return Offstage();
    }
    final size = MediaQuery.of(context).size;

    final pi = gFFI.ffiModel.pi;
    final isMac = pi.platform == kPeerPlatformMacOS;
    final isWin = pi.platform == kPeerPlatformWindows;
    final isLinux = pi.platform == kPeerPlatformLinux;
    final modifiers = <Widget>[
      wrap('Ctrl ', () {
        setState(() => inputModel.ctrl = !inputModel.ctrl);
      }, active: inputModel.ctrl),
      wrap(' Alt ', () {
        setState(() => inputModel.alt = !inputModel.alt);
      }, active: inputModel.alt),
      wrap('Shift', () {
        setState(() => inputModel.shift = !inputModel.shift);
      }, active: inputModel.shift),
      wrap(isMac ? ' Cmd ' : ' Win ', () {
        setState(() => inputModel.command = !inputModel.command);
      }, active: inputModel.command),
    ];
    final keys = <Widget>[
      wrap(
          ' Fn ',
          () => setState(
                () {
                  _fn = !_fn;
                  if (_fn) {
                    _more = false;
                  }
                },
              ),
          active: _fn),
      wrap(
          '',
          () => setState(
                () => _pin = !_pin,
              ),
          active: _pin,
          icon: Icons.push_pin),
      wrap(
          ' ... ',
          () => setState(
                () {
                  _more = !_more;
                  if (_more) {
                    _fn = false;
                  }
                },
              ),
          active: _more),
    ];
    final fn = <Widget>[
      SizedBox(width: 9999),
    ];
    for (var i = 1; i <= 12; ++i) {
      final name = 'F$i';
      fn.add(wrap(name, () {
        inputModel.inputKey('VK_$name');
      }));
    }
    final more = <Widget>[
      SizedBox(width: 9999),
      wrap('Esc', () {
        inputModel.inputKey('VK_ESCAPE');
      }),
      wrap('Tab', () {
        inputModel.inputKey('VK_TAB');
      }),
      wrap('Home', () {
        inputModel.inputKey('VK_HOME');
      }),
      wrap('End', () {
        inputModel.inputKey('VK_END');
      }),
      wrap('Ins', () {
        inputModel.inputKey('VK_INSERT');
      }),
      wrap('Del', () {
        inputModel.inputKey('VK_DELETE');
      }),
      wrap('PgUp', () {
        inputModel.inputKey('VK_PRIOR');
      }),
      wrap('PgDn', () {
        inputModel.inputKey('VK_NEXT');
      }),
      // to-do: support PrtScr on Mac
      if (isWin || isLinux)
        wrap('PrtScr', () {
          inputModel.inputKey('VK_SNAPSHOT');
        }),
      if (isWin || isLinux)
        wrap('ScrollLock', () {
          inputModel.inputKey('VK_SCROLL');
        }),
      if (isWin || isLinux)
        wrap('Pause', () {
          inputModel.inputKey('VK_PAUSE');
        }),
      if (isWin || isLinux)
        // Maybe it's better to call it "Menu"
        // https://en.wikipedia.org/wiki/Menu_key
        wrap('Menu', () {
          inputModel.inputKey('Apps');
        }),
      wrap('Enter', () {
        inputModel.inputKey('VK_ENTER');
      }),
      SizedBox(width: 9999),
      wrap('', () {
        inputModel.inputKey('VK_LEFT');
      }, icon: Icons.keyboard_arrow_left),
      wrap('', () {
        inputModel.inputKey('VK_UP');
      }, icon: Icons.keyboard_arrow_up),
      wrap('', () {
        inputModel.inputKey('VK_DOWN');
      }, icon: Icons.keyboard_arrow_down),
      wrap('', () {
        inputModel.inputKey('VK_RIGHT');
      }, icon: Icons.keyboard_arrow_right),
      wrap(isMac ? 'Cmd+C' : 'Ctrl+C', () {
        sendPrompt(isMac, 'VK_C');
      }),
      wrap(isMac ? 'Cmd+V' : 'Ctrl+V', () {
        sendPrompt(isMac, 'VK_V');
      }),
      wrap(isMac ? 'Cmd+S' : 'Ctrl+S', () {
        sendPrompt(isMac, 'VK_S');
      }),
    ];
    final space = size.width > 320 ? 4.0 : 2.0;
    // 500 ms is long enough for this widget to be built!
    Future.delayed(Duration(milliseconds: 500), () {
      _updateRect();
    });
    return Container(
        key: _key,
        color: Color(0xAA000000),
        padding: EdgeInsets.only(
            top: _keyboardVisibilityController.isVisible ? 24 : 4, bottom: 8),
        child: Wrap(
          spacing: space,
          runSpacing: space,
          children: <Widget>[SizedBox(width: 9999)] +
              modifiers +
              keys +
              (_fn ? fn : []) +
              (_more ? more : []),
        ));
  }
}

class ImagePaint extends StatelessWidget {
  final FfiModel ffiModel;
  ImagePaint({Key? key, required this.ffiModel}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final m = Provider.of<ImageModel>(context);
    final c = Provider.of<CanvasModel>(context);
    var s = c.scale;
    if (ffiModel.isPeerLinux) {
      final displays = ffiModel.pi.getCurDisplays();
      if (displays.isNotEmpty) {
        s = s / displays[0].scale;
      }
    }
    final adjust = c.getAdjustY();
    return CustomPaint(
      painter: ImagePainter(
          image: m.image, x: c.x / s, y: (c.y + adjust) / s, scale: s),
    );
  }
}

class CursorPaint extends StatelessWidget {
  late final String id;
  CursorPaint(this.id);

  @override
  Widget build(BuildContext context) {
    final m = Provider.of<CursorModel>(context);
    final c = Provider.of<CanvasModel>(context);
    final ffiModel = Provider.of<FfiModel>(context);
    final s = c.scale;
    double hotx = m.hotx;
    double hoty = m.hoty;
    var image = m.image;
    if (image == null) {
      if (preDefaultCursor.image != null) {
        image = preDefaultCursor.image;
        hotx = preDefaultCursor.image!.width / 2;
        hoty = preDefaultCursor.image!.height / 2;
      }
    }
    if (preForbiddenCursor.image != null &&
        !ffiModel.viewOnly &&
        !ffiModel.keyboard &&
        !ShowRemoteCursorState.find(id).value) {
      image = preForbiddenCursor.image;
      hotx = preForbiddenCursor.image!.width / 2;
      hoty = preForbiddenCursor.image!.height / 2;
    }
    if (image == null) {
      final adjust = c.getAdjustY();
      final screenX = m.x * s + c.x;
      final screenY = m.y * s + c.y + adjust;
      return Positioned.fill(
        child: IgnorePointer(
          child: CustomPaint(
            painter: _FallbackCursorPainter(x: screenX, y: screenY),
          ),
        ),
      );
    }

    final minSize = 12.0;
    double mins =
        minSize / (image.width > image.height ? image.width : image.height);
    double factor = 1.0;
    if (s < mins) {
      factor = s / mins;
    }
    final s2 = s < mins ? mins : s;
    final adjust = c.getAdjustY();
    return Positioned.fill(
      child: IgnorePointer(
        child: CustomPaint(
          painter: ImagePainter(
              image: image,
              x: (m.x - hotx) * factor + c.x / s2,
              y: (m.y - hoty) * factor + (c.y + adjust) / s2,
              scale: s2),
        ),
      ),
    );
  }
}

class _FallbackCursorPainter extends CustomPainter {
  final double x;
  final double y;
  _FallbackCursorPainter({required this.x, required this.y});

  @override
  void paint(Canvas canvas, Size size) {
    if (x.isNaN || y.isNaN || x < -5000 || y < -5000) return;
    final path = Path()
      ..moveTo(x, y)
      ..lineTo(x, y + 18)
      ..lineTo(x + 4.5, y + 14)
      ..lineTo(x + 8.5, y + 21)
      ..lineTo(x + 11, y + 19.5)
      ..lineTo(x + 7, y + 12.5)
      ..lineTo(x + 13, y + 12.5)
      ..close();
    canvas.drawPath(
      path,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.fill,
    );
    canvas.drawPath(
      path,
      Paint()
        ..color = Colors.black
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  @override
  bool shouldRepaint(covariant _FallbackCursorPainter oldDelegate) =>
      oldDelegate.x != x || oldDelegate.y != y;
}

void showOptions(
    BuildContext context, String id, OverlayDialogManager dialogManager) async {
  var displays = <Widget>[];
  final pi = gFFI.ffiModel.pi;
  final image = gFFI.ffiModel.getConnectionImageText();
  if (image != null) {
    displays.add(Padding(padding: const EdgeInsets.only(top: 8), child: image));
  }
  final privacyModeState = PrivacyModeState.find(id);
  if (pi.displays.length > 1 &&
      pi.currentDisplay != kAllDisplayValue &&
      (privacyModeState.isEmpty ||
          allowDisplaySwitchInPrivacyMode(pi, privacyModeState.value))) {
    final cur = pi.currentDisplay;
    final children = <Widget>[];
    final isDarkTheme = MyTheme.currentThemeMode() == ThemeMode.dark;
    final numColorSelected = Colors.white;
    final numColorUnselected = isDarkTheme ? Colors.grey : Colors.black87;
    // We can't use `Theme.of(context).primaryColor` here, the color is:
    // - light theme: 0xff2196f3 (Colors.blue)
    // - dark theme: 0xff212121 (the canvas color?)
    final numBgSelected =
        Theme.of(context).colorScheme.primary.withOpacity(0.6);
    for (var i = 0; i < pi.displays.length; ++i) {
      children.add(InkWell(
          onTap: () {
            if (i == cur) return;
            openMonitorInTheSameTab(i, gFFI, pi);
            gFFI.dialogManager.dismissAll();
          },
          child: Ink(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                  border: Border.all(color: Theme.of(context).hintColor),
                  borderRadius: BorderRadius.circular(2),
                  color: i == cur ? numBgSelected : null),
              child: Center(
                  child: Text((i + 1).toString(),
                      style: TextStyle(
                          color:
                              i == cur ? numColorSelected : numColorUnselected,
                          fontWeight: FontWeight.bold))))));
    }
    displays.add(Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Wrap(
          alignment: WrapAlignment.center,
          spacing: 8,
          children: children,
        )));
  }
  if (displays.isNotEmpty) {
    displays.add(const Divider(color: MyTheme.border));
  }

  List<TRadioMenu<String>> viewStyleRadios =
      await toolbarViewStyle(context, id, gFFI);
  List<TRadioMenu<String>> imageQualityRadios =
      await toolbarImageQuality(context, id, gFFI);
  List<TRadioMenu<String>> codecRadios = await toolbarCodec(context, id, gFFI);
  List<TToggleMenu> cursorToggles = await toolbarCursor(context, id, gFFI);
  List<TToggleMenu> displayToggles =
      await toolbarDisplayToggle(context, id, gFFI);
  if (isMobile) {
    displayToggles.insert(
        0,
        TToggleMenu(
            child: Text(translate('Lock canvas')),
            value: gFFI.canvasModel.locked,
            onChanged: (value) {
              final locked = value == true;
              gFFI.canvasModel.setLocked(locked);
              if (isAndroid) {
                bind.mainSetLocalOption(
                    key: 'lock-canvas', value: locked ? 'Y' : 'N');
                PeerProfileManager.updateActive(
                    id, (p) => p.lockCanvas = locked);
              }
            }));
  }

  List<TToggleMenu> privacyModeList = [];
  if (!isAndroid &&
      ((gFFI.ffiModel.pi.features.privacyMode && gFFI.ffiModel.keyboard) ||
          privacyModeState.isNotEmpty)) {
    privacyModeList = toolbarPrivacyMode(privacyModeState, context, id, gFFI);
    if (privacyModeList.length == 1) {
      displayToggles.add(privacyModeList[0]);
    }
  }

  dialogManager.show((setState, close, context) {
    var viewStyle =
        (viewStyleRadios.isNotEmpty ? viewStyleRadios[0].groupValue : '').obs;
    var imageQuality =
        (imageQualityRadios.isNotEmpty ? imageQualityRadios[0].groupValue : '')
            .obs;
    var codec = (codecRadios.isNotEmpty ? codecRadios[0].groupValue : '').obs;
    final radios = [
      for (var e in viewStyleRadios)
        Obx(() => getRadio<String>(
            e.child,
            e.value,
            viewStyle.value,
            e.onChanged != null
                ? (v) {
                    e.onChanged?.call(v);
                    if (v != null) viewStyle.value = v;
                  }
                : null)),
      // Show custom scale controls when custom view style is selected
      Obx(() => viewStyle.value == kRemoteViewStyleCustom
          ? MobileCustomScaleControls(ffi: gFFI)
          : const SizedBox.shrink()),
      const Divider(color: MyTheme.border),
      for (var e in imageQualityRadios)
        Obx(() => getRadio<String>(
            e.child,
            e.value,
            imageQuality.value,
            e.onChanged != null
                ? (v) {
                    e.onChanged?.call(v);
                    if (v != null) imageQuality.value = v;
                  }
                : null)),
      const Divider(color: MyTheme.border),
      for (var e in codecRadios)
        Obx(() => getRadio<String>(
            e.child,
            e.value,
            codec.value,
            e.onChanged != null
                ? (v) {
                    e.onChanged?.call(v);
                    if (v != null) codec.value = v;
                  }
                : null)),
      if (codecRadios.isNotEmpty) const Divider(color: MyTheme.border),
    ];
    final rxCursorToggleValues = cursorToggles.map((e) => e.value.obs).toList();
    final cursorTogglesList = cursorToggles
        .asMap()
        .entries
        .map((e) => Obx(() => CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            value: rxCursorToggleValues[e.key].value,
            onChanged: e.value.onChanged != null
                ? (v) {
                    e.value.onChanged?.call(v);
                    if (v != null) rxCursorToggleValues[e.key].value = v;
                  }
                : null,
            title: e.value.child)))
        .toList();

    final rxToggleValues = displayToggles.map((e) => e.value.obs).toList();
    final displayTogglesList = displayToggles
        .asMap()
        .entries
        .map((e) => Obx(() => CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            value: rxToggleValues[e.key].value,
            onChanged: e.value.onChanged != null
                ? (v) {
                    e.value.onChanged?.call(v);
                    if (v != null) rxToggleValues[e.key].value = v;
                  }
                : null,
            title: e.value.child)))
        .toList();
    final toggles = [
      ...cursorTogglesList,
      if (cursorToggles.isNotEmpty) const Divider(color: MyTheme.border),
      ...displayTogglesList,
    ];

    Widget privacyModeWidget = Offstage();
    if (privacyModeList.length > 1) {
      privacyModeWidget = ListTile(
        contentPadding: EdgeInsets.zero,
        visualDensity: VisualDensity.compact,
        title: Text(translate('Privacy mode')),
        onTap: () => setPrivacyModeDialog(
            dialogManager, privacyModeList, privacyModeState),
      );
    }

    var popupDialogMenus = List<Widget>.empty(growable: true);
    if (isAndroid && gFFI.ffiModel.keyboard) {
      final rxAutoFollow = isAutoFollowClientResolutionEnabled().obs;
      final savedRes = getLastSavedResolution();
      final resLabel = savedRes != null
          ? '连接时沿用上次分辨率 (${savedRes.$1}x${savedRes.$2})'
          : '连接时沿用上次分辨率';
      popupDialogMenus.add(Obx(() => CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            value: rxAutoFollow.value,
            title: Text(resLabel),
            onChanged: (v) {
              if (v == null) return;
              rxAutoFollow.value = v;
              bind.mainSetLocalOption(
                  key: _kOptAutoFollowClientResolution, value: v ? 'Y' : 'N');
              if (v) {
                applyFollowClientResolution(gFFI, autoMode: false);
              }
            },
          )));
    }
    final resolution = getResolutionMenu(gFFI, id);
    if (resolution != null) {
      popupDialogMenus.add(ListTile(
        contentPadding: EdgeInsets.zero,
        visualDensity: VisualDensity.compact,
        title: resolution.child,
        onTap: () {
          close();
          resolution.onPressed?.call();
        },
      ));
    }
    final virtualDisplayMenu = getVirtualDisplayMenu(gFFI, id);
    if (isAndroid &&
        gFFI.ffiModel.keyboard &&
        supportsVirtualDisplayOnly(gFFI)) {
      popupDialogMenus.add(ListTile(
        contentPadding: EdgeInsets.zero,
        visualDensity: VisualDensity.compact,
        leading: const Icon(Icons.link_off, size: 20),
        title: const Text('断开其他端并接管虚拟屏'),
        subtitle: const Text(
          '当设备被其他端虚拟屏占用无法控制时使用',
          style: TextStyle(fontSize: 12),
        ),
        onTap: () {
          close();
          takeOverVirtualDisplayFromOther(gFFI, id);
        },
      ));
    }
    if (virtualDisplayMenu != null) {
      popupDialogMenus.add(ListTile(
        contentPadding: EdgeInsets.zero,
        visualDensity: VisualDensity.compact,
        title: virtualDisplayMenu.child,
        onTap: () {
          close();
          virtualDisplayMenu.onPressed?.call();
        },
      ));
    }
    if (popupDialogMenus.isNotEmpty) {
      popupDialogMenus.add(const Divider(color: MyTheme.border));
    }

    return CustomAlertDialog(
      content: Column(
          mainAxisSize: MainAxisSize.min,
          children: displays +
              radios +
              popupDialogMenus +
              toggles +
              [privacyModeWidget]),
    );
  }, clickMaskDismiss: true, backDismiss: true).then((value) {
    _disableAndroidSoftKeyboard();
  });
}

const String _kOptAutoVirtualDisplayOnly = 'auto-virtual-display-only';

bool isAutoVirtualDisplayOnlyEnabled() {
  return bind.mainGetLocalOption(key: _kOptAutoVirtualDisplayOnly) != 'N';
}

bool supportsVirtualDisplayOnly(FFI ffi) {
  final privacyModeImpls = ffi.ffiModel.pi
      .platformAdditions[kPlatformAdditionsSupportedPrivacyModeImpl]
      as List<dynamic>?;
  return privacyModeImpls?.any((e) =>
          e is List &&
          e.isNotEmpty &&
          e[0] == kPrivacyModeImplVirtualDisplay) ??
      false;
}

TTextMenu? getVirtualDisplayMenu(FFI ffi, String id) {
  if (!showVirtualDisplayMenu(ffi)) {
    return null;
  }
  return TTextMenu(
    child: Text(translate("Virtual display")),
    onPressed: () {
      ffi.dialogManager.show((setState, close, context) {
        final children = getVirtualDisplayMenuChildren(ffi, id, close);
        final privacyModeState = PrivacyModeState.find(id);
        final pi = ffi.ffiModel.pi;
        final supportsVirtualOnly = supportsVirtualDisplayOnly(ffi);
        final canToggleVirtualOnly = !ffi.ffiModel.viewOnly &&
            (pi.features.privacyMode || privacyModeState.isNotEmpty);
        final rxAutoVirtualOnly = isAutoVirtualDisplayOnlyEnabled().obs;
        final virtualOnlyWidget = supportsVirtualOnly
            ? Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Obx(() {
                    final isVirtualOnlyOn = privacyModeState.value ==
                        kPrivacyModeImplVirtualDisplay;
                    return SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('仅在虚拟显示器显示'),
                      subtitle: Text(
                        isVirtualOnlyOn
                            ? '已关闭实体屏，关闭开关或断开连接后自动恢复'
                            : '自动创建虚拟屏并关闭实体屏（推荐）',
                        style: const TextStyle(fontSize: 12),
                      ),
                      value: isVirtualOnlyOn,
                      onChanged: canToggleVirtualOnly
                          ? (v) {
                              togglePrivacyModeTime = DateTime.now();
                              bind.sessionTogglePrivacyMode(
                                sessionId: ffi.sessionId,
                                implKey: kPrivacyModeImplVirtualDisplay,
                                on: v,
                              );
                              close();
                              showToast(v
                                  ? '正在切换为仅在虚拟显示器显示...'
                                  : '正在恢复实体显示器...');
                              if (v && isAutoFollowClientResolutionEnabled()) {
                                Future.delayed(
                                    const Duration(milliseconds: 2500), () {
                                  if (!ffi.closed) {
                                    applyFollowClientResolution(ffi,
                                        autoMode: true);
                                  }
                                });
                              }
                            }
                          : null,
                    );
                  }),
                  Obx(() => CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        visualDensity: VisualDensity.compact,
                        title: const Text('连接时默认开启「仅在虚拟显示器显示」',
                            style: TextStyle(fontSize: 13)),
                        value: rxAutoVirtualOnly.value,
                        onChanged: (v) {
                          if (v == null) return;
                          rxAutoVirtualOnly.value = v;
                          bind.mainSetLocalOption(
                              key: _kOptAutoVirtualDisplayOnly,
                              value: v ? 'Y' : 'N');
                          PeerProfileManager.updateActive(
                              id, (p) => p.virtualDisplayOnly = v);
                        },
                      )),
                  const SizedBox(height: 4),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      icon: const Icon(Icons.link_off, size: 16),
                      label: const Text('断开其他端并接管虚拟屏'),
                      onPressed: canToggleVirtualOnly
                          ? () {
                              close();
                              takeOverVirtualDisplayFromOther(ffi, id);
                            }
                          : null,
                    ),
                  ),
                ],
              )
            : const SizedBox.shrink();
        return CustomAlertDialog(
          title: Text(translate('Virtual display')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (supportsVirtualOnly) ...[
                virtualOnlyWidget,
                const Divider(),
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    '扩展屏模式',
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).hintColor,
                    ),
                  ),
                ),
              ],
              ...children,
            ],
          ),
        );
      }, clickMaskDismiss: true, backDismiss: true).then((value) {
        _disableAndroidSoftKeyboard();
      });
    },
  );
}

const String _kOptAutoFollowClientResolution = 'auto-follow-client-resolution';
const String _kOptLastSavedResolution = 'last-saved-resolution';

bool isAutoFollowClientResolutionEnabled() {
  return bind.mainGetLocalOption(key: _kOptAutoFollowClientResolution) != 'N';
}

(int, int)? getLastSavedResolution() {
  final raw = bind.mainGetLocalOption(key: _kOptLastSavedResolution).trim();
  final parts = raw.split('x');
  if (parts.length != 2) return null;
  final w = int.tryParse(parts[0]);
  final h = int.tryParse(parts[1]);
  if (w == null || h == null || w < 320 || h < 240) return null;
  return (w, h);
}

void saveLastResolution(int w, int h) {
  bind.mainSetLocalOption(key: _kOptLastSavedResolution, value: '${w}x${h}');
}

(int, int) getClientPhysicalResolution({double scale = 1.0}) {
  final view = WidgetsBinding.instance.platformDispatcher.views.first;
  final displaySize = view.display.size;
  final windowSize = view.physicalSize;
  double baseW = displaySize.width > 0 ? displaySize.width : windowSize.width;
  double baseH = displaySize.height > 0 ? displaySize.height : windowSize.height;
  final windowIsLandscape = windowSize.width >= windowSize.height;
  if (windowIsLandscape && baseW < baseH) {
    final tmp = baseW;
    baseW = baseH;
    baseH = tmp;
  } else if (!windowIsLandscape && baseW > baseH) {
    final tmp = baseW;
    baseW = baseH;
    baseH = tmp;
  }
  int roundEven(double v) => ((v / 2.0).round() * 2).clamp(640, 7680);
  return (
    roundEven(baseW * scale),
    roundEven(baseH * scale),
  );
}

Future<void> takeOverVirtualDisplayFromOther(FFI ffi, String id) async {
  if (ffi.closed) return;
  showToast('正在释放其他端虚拟屏占用并接管...');
  togglePrivacyModeTime = DateTime.now();
  await bind.sessionTogglePrivacyMode(
    sessionId: ffi.sessionId,
    implKey: kPrivacyModeImplVirtualDisplay,
    on: false,
  );
  await Future.delayed(const Duration(milliseconds: 900));
  if (ffi.closed) return;
  togglePrivacyModeTime = DateTime.now();
  await bind.sessionTogglePrivacyMode(
    sessionId: ffi.sessionId,
    implKey: kPrivacyModeImplVirtualDisplay,
    on: true,
  );
  showToast('已接管虚拟显示器，正在恢复分辨率...');
  await Future.delayed(const Duration(milliseconds: 2400));
  if (ffi.closed) return;
  final preset = PeerProfileManager.load(
      PeerProfileManager.getActiveProfileKey(id));
  if (preset.resWidth != null && preset.resHeight != null) {
    await applyFollowClientResolution(ffi,
        width: preset.resWidth, height: preset.resHeight, autoMode: true);
  } else if (isAutoFollowClientResolutionEnabled()) {
    await applyFollowClientResolution(ffi, autoMode: true);
  }
}

Future<void> applyFollowClientResolution(
  FFI ffi, {
  int? width,
  int? height,
  bool autoMode = false,
}) async {
  final ffiModel = ffi.ffiModel;
  final pi = ffiModel.pi;
  final display = pi.tryGetDisplayIfNotAllDisplay(display: pi.currentDisplay);
  if (!ffiModel.keyboard || pi.displays.isEmpty) return;

  int? sendW = width;
  int? sendH = height;
  if (sendW == null || sendH == null) {
    final saved = getLastSavedResolution();
    if (saved == null) return;
    sendW = saved.$1;
    sendH = saved.$2;
  }

  if (display != null && display.width == sendW && display.height == sendH) {
    if (!autoMode) {
      showToast('当前已是 ${sendW}x${sendH}');
    }
    return;
  }

  final isVirtualActive = (display?.isVirtualDisplayResolution ?? false) ||
      PrivacyModeState.find(ffi.id).value == kPrivacyModeImplVirtualDisplay;
  if (!autoMode &&
      !isVirtualActive &&
      supportsVirtualDisplayOnly(ffi) &&
      ffi.ffiModel.pi.features.privacyMode) {
    showToast('正在激活虚拟显示器并应用 ${sendW}x${sendH}...');
    await bind.sessionTogglePrivacyMode(
      sessionId: ffi.sessionId,
      implKey: kPrivacyModeImplVirtualDisplay,
      on: true,
    );
    await Future.delayed(const Duration(milliseconds: 2200));
    if (ffi.closed) return;
  }

  final latestPi = ffi.ffiModel.pi;
  int targetDisplay = latestPi.currentDisplay;
  if (targetDisplay == kAllDisplayValue ||
      targetDisplay < 0 ||
      targetDisplay >= latestPi.displays.length) {
    final vIdx =
        latestPi.displays.indexWhere((d) => d.isVirtualDisplayResolution);
    targetDisplay = vIdx >= 0 ? vIdx : 0;
  }

  await bind.sessionChangeResolution(
    sessionId: ffi.sessionId,
    display: targetDisplay,
    width: sendW,
    height: sendH,
  );
  if (isAndroid && !autoMode) {
    PeerProfileManager.updateActive(ffi.id, (p) {
      p.resWidth = sendW;
      p.resHeight = sendH;
    });
  }

  if (!autoMode) {
    showToast('已切换分辨率为 ${sendW}x${sendH}');
  }
}

TTextMenu? getResolutionMenu(FFI ffi, String id) {
  final ffiModel = ffi.ffiModel;
  final pi = ffiModel.pi;
  final resolutions = pi.resolutions;
  final display = pi.tryGetDisplayIfNotAllDisplay(display: pi.currentDisplay);

  final visible = ffiModel.keyboard &&
      (isAndroid
          ? pi.displays.isNotEmpty
          : (display != null && resolutions.length > 1));
  if (!visible) return null;

  return TTextMenu(
    child: Text(translate("Resolution")),
    onPressed: () {
      ffi.dialogManager.show((setState, close, context) {
        final currentRes =
            display != null ? '${display.width}x${display.height}' : '';
        final children = <Widget>[];
        if (isAndroid) {
          final presets = [
            (1.0, '跟随本机原生'),
            (0.75, '跟随本机 75%'),
            (0.50, '跟随本机 50%'),
          ];
          for (final p in presets) {
            final (w, h) = getClientPhysicalResolution(scale: p.$1);
            final selected = currentRes == '${w}x${h}';
            children.add(ListTile(
              dense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 4),
              leading: Icon(
                selected
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
                size: 20,
                color: selected ? Theme.of(context).colorScheme.primary : null,
              ),
              title: Text('${p.$2} (${w}x${h})'),
              onTap: () {
                close();
                saveLastResolution(w, h);
                applyFollowClientResolution(ffi,
                    width: w, height: h, autoMode: false);
              },
            ));
          }
          if (resolutions.isNotEmpty) {
            children.add(const Divider(color: MyTheme.border));
          }
        }
        children.addAll(resolutions
            .map((e) => getRadio<String>(
                  Text('${e.width}x${e.height}'),
                  '${e.width}x${e.height}',
                  currentRes,
                  (value) {
                    close();
                    if (isAndroid) {
                      saveLastResolution(e.width, e.height);
                    }
                    bind.sessionChangeResolution(
                      sessionId: ffi.sessionId,
                      display: pi.currentDisplay,
                      width: e.width,
                      height: e.height,
                    );
                  },
                ))
            .toList());
        return CustomAlertDialog(
          title: Text(translate('Resolution')),
          content: ConstrainedBox(
            constraints: BoxConstraints(
                maxHeight: MediaQuery.of(context).size.height * 0.6),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: children,
              ),
            ),
          ),
        );
      }, clickMaskDismiss: true, backDismiss: true).then((value) {
        _disableAndroidSoftKeyboard();
      });
    },
  );
}

void sendPrompt(bool isMac, String key) {
  final old = isMac ? gFFI.inputModel.command : gFFI.inputModel.ctrl;
  if (isMac) {
    gFFI.inputModel.command = true;
  } else {
    gFFI.inputModel.ctrl = true;
  }
  gFFI.inputModel.inputKey(key);
  if (isMac) {
    gFFI.inputModel.command = old;
  } else {
    gFFI.inputModel.ctrl = old;
  }
}

class FABLocation extends FloatingActionButtonLocation {
  FloatingActionButtonLocation location;
  double offsetX;
  double offsetY;
  FABLocation(this.location, this.offsetX, this.offsetY);

  @override
  Offset getOffset(ScaffoldPrelayoutGeometry scaffoldGeometry) {
    final offset = location.getOffset(scaffoldGeometry);
    return Offset(offset.dx + offsetX, offset.dy + offsetY);
  }
}
