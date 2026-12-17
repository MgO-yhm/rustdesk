import 'package:flutter/material.dart';
import '../../common.dart';
import '../../consts.dart';
import '../../models/input_model.dart';
import '../../models/model.dart';

class FloatingFunctionKeypad extends StatefulWidget {
  final FFI ffi;
  final VoidCallback onClose;
  final VoidCallback onOpenSystemKeyboard;

  const FloatingFunctionKeypad({
    Key? key,
    required this.ffi,
    required this.onClose,
    required this.onOpenSystemKeyboard,
  }) : super(key: key);

  @override
  State<FloatingFunctionKeypad> createState() => _FloatingFunctionKeypadState();
}

class _FloatingFunctionKeypadState extends State<FloatingFunctionKeypad> {
  double _dx = 0.0;
  double _dy = 0.0;
  bool _positioned = false;
  bool _showFnRow = true;

  InputModel get inputModel => widget.ffi.inputModel;

  void _sendKey(String key) {
    inputModel.inputKey(key);
  }

  void _sendCombo(String vkKey, {bool ctrl = false, bool alt = false, bool win = false}) {
    final oldCtrl = inputModel.ctrl;
    final oldAlt = inputModel.alt;
    final oldWin = inputModel.command;
    if (ctrl) inputModel.ctrl = true;
    if (alt) inputModel.alt = true;
    if (win) inputModel.command = true;
    inputModel.inputKey(vkKey);
    inputModel.ctrl = oldCtrl;
    inputModel.alt = oldAlt;
    inputModel.command = oldWin;
  }

  Widget _keyBtn(String label, VoidCallback onTap,
      {bool active = false, IconData? icon, double width = 48}) {
    return Material(
      color: active
          ? MyTheme.accent.withOpacity(0.85)
          : Colors.white.withOpacity(0.10),
      borderRadius: BorderRadius.circular(7),
      child: InkWell(
        borderRadius: BorderRadius.circular(7),
        onTap: onTap,
        child: Container(
          constraints: BoxConstraints(minWidth: width, minHeight: 32),
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
          alignment: Alignment.center,
          child: icon != null
              ? Icon(icon, size: 15, color: Colors.white)
              : Text(
                  label,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final screenW = media.size.width;
    final screenH = media.size.height;
    final panelW = (screenW * 0.86).clamp(320.0, 480.0);

    if (!_positioned) {
      _positioned = true;
      _dx = (screenW - panelW) / 2.0;
      _dy = (screenH - 250.0).clamp(40.0, screenH - 120.0);
    }

    final clampedX = _dx.clamp(4.0, (screenW - panelW - 4.0).clamp(4.0, screenW));
    final clampedY = _dy.clamp(8.0, (screenH - 160.0).clamp(8.0, screenH));

    final isMac = widget.ffi.ffiModel.pi.platform == kPeerPlatformMacOS;

    return Positioned(
      left: clampedX,
      top: clampedY,
      child: Material(
        color: Colors.transparent,
        child: Container(
          width: panelW,
          decoration: BoxDecoration(
            color: const Color(0xBA16161A),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.white.withOpacity(0.16)),
            boxShadow: const [
              BoxShadow(
                color: Colors.black45,
                blurRadius: 14,
                offset: Offset(0, 6),
              ),
            ],
          ),
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onPanUpdate: (d) {
                  setState(() {
                    _dx += d.delta.dx;
                    _dy += d.delta.dy;
                  });
                },
                child: Row(
                  children: [
                    const Icon(Icons.drag_indicator,
                        size: 16, color: Colors.white54),
                    const SizedBox(width: 4),
                    const Text(
                      '悬浮功能键盘',
                      style: TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const Spacer(),
                    InkWell(
                      onTap: () => setState(() => _showFnRow = !_showFnRow),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 4),
                        child: Text(
                          _showFnRow ? '收起 F区' : 'F1-F12',
                          style: const TextStyle(
                              color: Colors.lightBlueAccent, fontSize: 11),
                        ),
                      ),
                    ),
                    InkWell(
                      onTap: widget.onOpenSystemKeyboard,
                      child: const Padding(
                        padding:
                            EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.keyboard_alt_outlined,
                                size: 14, color: Colors.white70),
                            SizedBox(width: 3),
                            Text('系统键盘',
                                style: TextStyle(
                                    color: Colors.white70, fontSize: 11)),
                          ],
                        ),
                      ),
                    ),
                    InkWell(
                      onTap: widget.onClose,
                      child: const Padding(
                        padding: EdgeInsets.all(4),
                        child:
                            Icon(Icons.close, size: 16, color: Colors.white70),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 5,
                runSpacing: 5,
                children: [
                  _keyBtn('Ctrl', () => setState(() => inputModel.ctrl = !inputModel.ctrl),
                      active: inputModel.ctrl),
                  _keyBtn('Alt', () => setState(() => inputModel.alt = !inputModel.alt),
                      active: inputModel.alt),
                  _keyBtn('Shift', () => setState(() => inputModel.shift = !inputModel.shift),
                      active: inputModel.shift),
                  _keyBtn(isMac ? 'Cmd' : 'Win',
                      () => setState(() => inputModel.command = !inputModel.command),
                      active: inputModel.command),
                  _keyBtn('Esc', () => _sendKey('VK_ESCAPE')),
                  _keyBtn('Tab', () => _sendKey('VK_TAB')),
                  _keyBtn('Ins', () => _sendKey('VK_INSERT')),
                  _keyBtn('Del', () => _sendKey('VK_DELETE')),
                ],
              ),
              const SizedBox(height: 5),
              Wrap(
                spacing: 5,
                runSpacing: 5,
                children: [
                  _keyBtn('Home', () => _sendKey('VK_HOME')),
                  _keyBtn('End', () => _sendKey('VK_END')),
                  _keyBtn('PgUp', () => _sendKey('VK_PRIOR')),
                  _keyBtn('PgDn', () => _sendKey('VK_NEXT')),
                  _keyBtn('PrtSc', () => _sendKey('VK_SNAPSHOT')),
                  _keyBtn('Bksp', () => _sendKey('VK_BACK')),
                  _keyBtn('Enter', () => _sendKey('VK_ENTER')),
                  _keyBtn('Space', () => _sendKey('VK_SPACE')),
                ],
              ),
              const SizedBox(height: 5),
              Wrap(
                spacing: 5,
                runSpacing: 5,
                children: [
                  _keyBtn('Ctrl+C', () => _sendCombo('VK_C', ctrl: true), width: 44),
                  _keyBtn('Ctrl+V', () => _sendCombo('VK_V', ctrl: true), width: 44),
                  _keyBtn('Ctrl+X', () => _sendCombo('VK_X', ctrl: true), width: 44),
                  _keyBtn('Ctrl+Z', () => _sendCombo('VK_Z', ctrl: true), width: 44),
                  _keyBtn('Ctrl+A', () => _sendCombo('VK_A', ctrl: true), width: 44),
                  _keyBtn('Alt+Tab', () => _sendCombo('VK_TAB', alt: true), width: 48),
                  _keyBtn('↑', () => _sendKey('VK_UP'), width: 34),
                  _keyBtn('↓', () => _sendKey('VK_DOWN'), width: 34),
                  _keyBtn('←', () => _sendKey('VK_LEFT'), width: 34),
                  _keyBtn('→', () => _sendKey('VK_RIGHT'), width: 34),
                ],
              ),
              if (_showFnRow) ...[
                const SizedBox(height: 5),
                Wrap(
                  spacing: 5,
                  runSpacing: 5,
                  children: [
                    for (int i = 1; i <= 12; i++)
                      _keyBtn('F$i', () => _sendKey('VK_F$i'), width: 34),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
