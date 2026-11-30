// Shared raw xterm view for an external collaboration task's real PTY
// (`leadId` + `terminalId`), reusing `TaskTerminalController` (backed by
// `TerminalAttachment`), `TerminalKeyboard`, `TerminalModifiers`, and xterm.
//
// Uses the provider's vendor/CLI `ProviderTerminalPalette` (light or dark,
// honoring host-selected CLI themes while preserving truecolor output) — zero
// DSH accent colors leak into external provider terminals.

import 'dart:async';
import 'dart:math' as math;

import 'package:dsh_client/dsh_client.dart' show RuntimeSupport;
import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xterm/xterm.dart';

import '../../l10n/l10n.dart';
import '../../state/android_features.dart';
import '../../state/collaboration_state.dart';
import '../../state/runtime_capabilities_state.dart';
import '../../state/terminal_state.dart';
import '../common/brief_notice.dart';
import '../common/field_paste.dart';
import '../terminal/terminal_keyboard.dart';
import '../terminal/terminal_keys.dart';
import '../theme/app_icons.dart';
import '../theme/motion.dart';
import '../theme/typography.dart';
import 'provider_theme.dart';

class CollaborationTerminalView extends ConsumerStatefulWidget {
  const CollaborationTerminalView({
    super.key,
    required this.leadId,
    required this.terminalId,
    required this.spec,
    this.active = true,
  });

  final String leadId;
  final String? terminalId;
  final ProviderVisualSpec spec;

  /// True while the raw terminal tab is visible; unfocused when hidden so the
  /// soft keyboard closes cleanly without detaching the PTY.
  final bool active;

  @override
  ConsumerState<CollaborationTerminalView> createState() => _CollaborationTerminalViewState();
}

class _CollaborationTerminalViewState extends ConsumerState<CollaborationTerminalView>
    with FieldPaste<CollaborationTerminalView> {
  final _focus = FocusNode(debugLabel: 'collab-terminal');
  final _modifiers = TerminalModifiers();
  final _selection = TerminalController();
  var _scroll = ScrollController();
  final _stack = GlobalKey();
  var _view = GlobalKey<TerminalViewState>();
  final _keyboard = GlobalKey<TerminalKeyboardState>();
  final _pointers = <int, Offset>{};
  double? _pinchSpan;
  double _pinchFont = TerminalFontSize.fallback;
  String? _composing;

  ProviderTerminalPalette get _palette => widget.spec.terminalPalette;

  TaskTerminalKey? get _key {
    final id = widget.terminalId;
    if (id == null || id.isEmpty) return null;
    return (leadId: widget.leadId, terminalId: id);
  }

  @override
  void didUpdateWidget(CollaborationTerminalView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.terminalId != widget.terminalId || oldWidget.leadId != widget.leadId) {
      _selection.clearSelection();
      cancelPaste();
      _composing = null;
      _view = GlobalKey<TerminalViewState>();
      final old = _scroll;
      _scroll = ScrollController();
      WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
    }
    if (oldWidget.active && !widget.active && _focus.hasFocus) {
      _focus.unfocus();
    }
  }

  @override
  void dispose() {
    _focus.dispose();
    _modifiers.dispose();
    _selection.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _toBottom() {
    if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
  }

  void _onText(Terminal terminal, String text) {
    if (_modifiers.any && text.runes.length == 1) {
      final m = _modifiers.consume();
      terminal.textInput(withModifiers(text, ctrl: m.ctrl, alt: m.alt));
    } else {
      terminal.textInput(text);
    }
    _toBottom();
  }

  void _onBackspace(Terminal terminal) {
    final m = _modifiers.consume();
    terminal.keyInput(TerminalKey.backspace, ctrl: m.ctrl, alt: m.alt);
    _toBottom();
  }

  void _onEnter(Terminal terminal) {
    final m = _modifiers.consume();
    terminal.keyInput(TerminalKey.enter, ctrl: m.ctrl, alt: m.alt);
    _toBottom();
  }

  void _onExtraKey(Terminal terminal, TerminalExtraKey key) {
    _keyboard.currentState?.flushComposing();
    final m = _modifiers.consume();
    key.send(terminal, ctrl: m.ctrl, alt: m.alt);
    _toBottom();
  }

  KeyEventResult _onKeyEvent(Terminal terminal, FocusNode node, KeyEvent event) {
    if (_keyboard.currentState?.composing ?? false) return KeyEventResult.skipRemainingHandlers;
    if (event is KeyUpEvent || !_modifiers.any) return KeyEventResult.ignored;
    final character = event.character;
    if (character == null || character.runes.length != 1 || character.codeUnitAt(0) < 0x20) {
      return KeyEventResult.ignored;
    }
    _onText(terminal, character);
    return KeyEventResult.handled;
  }

  double _span() {
    final points = _pointers.values.take(2).toList();
    return (points[0] - points[1]).distance;
  }

  void _pointerDown(PointerDownEvent event) {
    _pointers[event.pointer] = event.position;
    if (_pointers.length == 2) {
      _pinchSpan = _span();
      _pinchFont = ref.read(terminalFontSizeProvider);
      _selection.clearSelection();
    }
  }

  void _pointerMove(PointerMoveEvent event) {
    if (!_pointers.containsKey(event.pointer)) return;
    _pointers[event.pointer] = event.position;
    final start = _pinchSpan;
    if (start == null || start < 16 || _pointers.length < 2) return;
    ref.read(terminalFontSizeProvider.notifier).set(_pinchFont * _span() / start);
  }

  void _pointerUp(PointerEvent event) {
    _pointers.remove(event.pointer);
    if (_pointers.length < 2) _pinchSpan = null;
  }

  Future<void> _copy(Terminal terminal) async {
    final range = _selection.selection;
    if (range == null) return;
    final text = terminal.buffer.getText(range);
    _selection.clearSelection();
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    showBriefNotice(context, appL10n.commonCopied);
  }

  Future<void> _paste(TaskTerminalKey key, Terminal terminal) async {
    _selection.clearSelection();
    final text = await readClipboard();
    if (text == null || text.isEmpty || !mounted) return;
    final current = ref.read(taskTerminalProvider(key));
    if (current.terminal != terminal || !current.canType) return;
    terminal.paste(text);
    _toBottom();
  }

  Offset? _selectionBarAnchor() {
    final range = _selection.selection?.normalized;
    final render = _view.currentState?.renderTerminal;
    final stack = _stack.currentContext?.findRenderObject();
    if (range == null || render == null || !render.hasSize || stack is! RenderBox || !stack.hasSize) return null;
    Offset at(Offset local) => stack.globalToLocal(render.localToGlobal(local));
    final begin = at(render.getOffset(range.begin));
    final end = at(render.getOffset(range.end));
    final cell = render.cellSize;
    const gap = 8.0;
    const barHeight = 36.0;
    final above = begin.dy - gap - barHeight;
    final below = end.dy + cell.height + gap;
    final limit = stack.size.height - barHeight - gap;
    final top = (above >= gap ? above : below).clamp(gap, limit < gap ? gap : limit);
    final x = range.begin.y == range.end.y ? (begin.dx + end.dx) / 2 : stack.size.width / 2;
    return Offset(x, top);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final palette = _palette;
    final key = _key;
    final ohos = ref.watch(operatingSystemProvider) == 'ohos';
    final capabilities = ohos ? ref.watch(runtimeCapabilitiesProvider) : null;
    final noPty = capabilities?.value?.shell.pty == RuntimeSupport.unsupported;

    if (key == null) {
      return _TerminalShellBox(
        palette: palette,
        child: _CenteredMessage(
          palette: palette,
          icon: AppIcons.terminal,
          title: l10n.collabTerminalNoId,
        ),
      );
    }

    final state = ref.watch(taskTerminalProvider(key));
    final controller = ref.read(taskTerminalProvider(key).notifier);
    final font = ref.watch(terminalFontSizeProvider);

    if (state.offline) {
      return _TerminalShellBox(
        palette: palette,
        child: _CenteredMessage(palette: palette, icon: AppIcons.offline, title: TerminalCopy.offline),
      );
    }
    if (!state.supported || noPty) {
      return _TerminalShellBox(
        palette: palette,
        child: _CenteredMessage(
          palette: palette,
          icon: AppIcons.terminal,
          title: l10n.botsTerminalUnsupported,
          message: noPty
              ? l10n.harmonyTerminalNoPty
              : (ohos ? l10n.harmonyTerminalSupportedHosts : l10n.botsTerminalSupportedHosts),
        ),
      );
    }

    final canType = widget.active && state.canType;
    final terminal = state.terminal;

    Widget screen = TerminalView(
      terminal,
      key: _view,
      controller: _selection,
      scrollController: _scroll,
      theme: canType ? palette.theme : palette.quiet,
      textStyle: TerminalStyle(
        fontSize: font,
        fontFamily: AppType.monoFamily,
        fontFamilyFallback: AppType.monoFallback,
      ),
      backgroundOpacity: 0,
      focusNode: _focus,
      autofocus: false,
      hardwareKeyboardOnly: true,
      readOnly: !canType,
      keyboardAppearance: palette.brightness,
      onTapUp: (_, _) {
        if (canType) _keyboard.currentState?.show();
      },
      onKeyEvent: (node, event) => _onKeyEvent(terminal, node, event),
    );
    screen = MediaQuery.removePadding(
      context: context,
      removeTop: true,
      removeBottom: true,
      removeLeft: true,
      removeRight: true,
      child: screen,
    );
    screen = Listener(
      onPointerDown: _pointerDown,
      onPointerMove: _pointerMove,
      onPointerUp: _pointerUp,
      onPointerCancel: _pointerUp,
      child: Padding(padding: const EdgeInsets.fromLTRB(12, 10, 12, 6), child: screen),
    );
    screen = TerminalKeyboard(
      key: _keyboard,
      focusNode: _focus,
      enabled: canType,
      deferAfterAndroidInsetLoss: ref.watch(operatingSystemProvider) == 'android',
      onText: (text) => _onText(terminal, text),
      onBackspace: () => _onBackspace(terminal),
      onEnter: () => _onEnter(terminal),
      onComposing: (text) {
        if (text != _composing && mounted) setState(() => _composing = text);
      },
      child: screen,
    );

    final bottom = _buildBottomBar(context, state, controller);

    return _TerminalShellBox(
      palette: palette,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _TerminalHeaderStrip(
            palette: palette,
            state: state,
            onToggleReadOnly: state.phase == TerminalPhase.live && state.writable
                ? () {
                    final next = !state.readOnlyLocked;
                    controller.setReadOnlyLocked(next);
                    if (next && _focus.hasFocus) _focus.unfocus();
                  }
                : null,
            onTakeOver: state.takenByOther ? controller.reconnect : null,
            onReconnect: state.phase == TerminalPhase.disconnected ? controller.reconnect : null,
          ),
          Container(height: 0.5, color: palette.hairline),
          Expanded(
            child: Stack(
              key: _stack,
              children: [
                Positioned.fill(
                  child: state.phase == TerminalPhase.missing
                      ? _CenteredMessage(
                          palette: palette,
                          icon: AppIcons.terminal,
                          title: l10n.botsTerminalGone,
                        )
                      : screen,
                ),
                if (state.phase != TerminalPhase.missing)
                  ListenableBuilder(
                    listenable: _selection,
                    builder: (context, _) {
                      final anchor = _selectionBarAnchor();
                      if (anchor == null) return const SizedBox.shrink();
                      return Positioned.fill(
                        child: CustomSingleChildLayout(
                          delegate: _AnchorDelegate(anchor),
                          child: _VendorSelectionBar(
                            palette: palette,
                            onCopy: () => unawaited(_copy(terminal)),
                            onPaste: canType ? () => unawaited(_paste(key, terminal)) : null,
                          ),
                        ),
                      );
                    },
                  ),
                if (_composing case final text? when text.isNotEmpty)
                  Positioned(
                    left: 12,
                    bottom: 8,
                    child: DecoratedBox(
                      decoration: ShapeDecoration(color: palette.keyBackground, shape: const StadiumBorder()),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                        child: Text(
                          text,
                          style: AppType.mono(size: 13.5, color: palette.foreground).copyWith(
                            decoration: TextDecoration.underline,
                            decorationColor: palette.cursor,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Container(height: 0.5, color: palette.hairline),
          ColoredBox(color: palette.barBackground, child: bottom),
        ],
      ),
    );
  }

  Widget _buildBottomBar(BuildContext context, TaskTerminalState state, TaskTerminalController controller) {
    final l10n = context.l10n;
    final palette = _palette;
    return switch (state.phase) {
      TerminalPhase.live when state.canType => _VendorExtraKeysRow(
        palette: palette,
        modifiers: _modifiers,
        onKey: (k) => _onExtraKey(state.terminal, k),
      ),
      TerminalPhase.live when state.readOnlyLocked => _VendorStatusBar(
        palette: palette,
        label: l10n.collabTerminalReadOnlyLock,
        actionLabel: l10n.collabTerminalUnlockInput,
        onAction: () => controller.setReadOnlyLocked(false),
      ),
      TerminalPhase.live => _VendorStatusBar(
        palette: palette,
        label: l10n.collabTerminalOtherController,
        actionLabel: l10n.collabTerminalTakeControl,
        onAction: controller.reconnect,
      ),
      TerminalPhase.starting => _VendorStatusBar(palette: palette, label: l10n.botsTerminalStarting, busy: true),
      TerminalPhase.connecting => _VendorStatusBar(palette: palette, label: l10n.botsTerminalConnecting, busy: true),
      TerminalPhase.disconnected => _VendorStatusBar(
        palette: palette,
        label: state.message ?? l10n.botsTerminalDisconnected,
        actionLabel: l10n.botsTerminalReconnect,
        onAction: controller.reconnect,
      ),
      TerminalPhase.ended => _VendorStatusBar(
        palette: palette,
        label: switch (state.exitCode) {
          null || 0 => l10n.botsTerminalEnded,
          final code => l10n.botsTerminalExitCode(code),
        },
      ),
      TerminalPhase.missing || TerminalPhase.failed => _VendorStatusBar(
        palette: palette,
        label: state.message ?? l10n.botsTerminalGone,
      ),
    };
  }
}

class _TerminalShellBox extends StatelessWidget {
  const _TerminalShellBox({required this.palette, required this.child});

  final ProviderTerminalPalette palette;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      key: const ValueKey('collab-terminal-shell'),
      decoration: BoxDecoration(
        color: palette.background,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: palette.hairline, width: 0.75),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: Material(type: MaterialType.transparency, child: child),
      ),
    );
  }
}

class _TerminalHeaderStrip extends StatelessWidget {
  const _TerminalHeaderStrip({
    required this.palette,
    required this.state,
    this.onToggleReadOnly,
    this.onTakeOver,
    this.onReconnect,
  });

  final ProviderTerminalPalette palette;
  final TaskTerminalState state;
  final VoidCallback? onToggleReadOnly;
  final VoidCallback? onTakeOver;
  final VoidCallback? onReconnect;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final info = state.info;
    final dotColor = switch (state.phase) {
      TerminalPhase.live when state.canType => palette.cursor,
      TerminalPhase.live => palette.ansi[3],
      TerminalPhase.connecting || TerminalPhase.starting => palette.muted,
      TerminalPhase.disconnected => palette.ansi[1],
      TerminalPhase.ended || TerminalPhase.missing || TerminalPhase.failed => palette.muted,
    };
    final statusText = switch (state.phase) {
      TerminalPhase.live when state.readOnlyLocked => l10n.collabTerminalReadOnlyLock,
      TerminalPhase.live when state.writable => l10n.collabTerminalLive,
      TerminalPhase.live => l10n.collabTerminalReadOnlyLock,
      TerminalPhase.connecting || TerminalPhase.starting => l10n.botsTerminalConnecting,
      TerminalPhase.disconnected => l10n.botsTerminalDisconnected,
      TerminalPhase.ended => l10n.botsTerminalEnded,
      TerminalPhase.missing || TerminalPhase.failed => l10n.botsTerminalGone,
    };
    final dims = info == null ? null : '${info.cols}×${info.rows}';

    return Container(
      color: palette.barBackground,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Row(
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
          ),
          const SizedBox(width: 8),
          Text(statusText, style: AppType.monoLabel(color: palette.foreground, weight: FontWeight.w600)),
          if (dims != null) ...[
            const SizedBox(width: 8),
            Text(dims, style: AppType.monoLabel(color: palette.muted)),
          ],
          const Spacer(),
          if (onToggleReadOnly != null)
            _StripChipButton(
              key: const ValueKey('collab-terminal-readonly-toggle'),
              palette: palette,
              icon: state.readOnlyLocked ? AppIcons.unlock : AppIcons.lock,
              label: state.readOnlyLocked ? l10n.collabTerminalUnlockInput : l10n.collabTerminalLockInput,
              onTap: onToggleReadOnly!,
            )
          else if (onTakeOver != null)
            _StripChipButton(
              key: const ValueKey('collab-terminal-takeover'),
              palette: palette,
              icon: AppIcons.terminal,
              label: l10n.collabTerminalTakeControl,
              onTap: onTakeOver!,
            )
          else if (onReconnect != null)
            _StripChipButton(
              key: const ValueKey('collab-terminal-reconnect'),
              palette: palette,
              icon: AppIcons.refresh,
              label: l10n.botsTerminalReconnect,
              onTap: onReconnect!,
            ),
        ],
      ),
    );
  }
}

class _StripChipButton extends StatelessWidget {
  const _StripChipButton({
    super.key,
    required this.palette,
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final ProviderTerminalPalette palette;
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: palette.keyBackground,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: palette.hairline, width: 0.75),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: palette.foreground),
            const SizedBox(width: 5),
            Text(label, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: palette.foreground)),
          ],
        ),
      ),
    );
  }
}

class _CenteredMessage extends StatelessWidget {
  const _CenteredMessage({required this.palette, required this.icon, required this.title, this.message});

  final ProviderTerminalPalette palette;
  final IconData icon;
  final String title;
  final String? message;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 28, color: palette.muted),
            const SizedBox(height: 12),
            Text(
              title,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: palette.foreground),
            ),
            if (message != null && message!.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                message!,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12.5, color: palette.muted, height: 1.45),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _VendorStatusBar extends StatelessWidget {
  const _VendorStatusBar({
    required this.palette,
    required this.label,
    this.busy = false,
    this.actionLabel,
    this.onAction,
  });

  final ProviderTerminalPalette palette;
  final String label;
  final bool busy;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: TerminalBar.height,
      child: Padding(
        padding: const EdgeInsets.only(left: 14, right: 8),
        child: Row(
          children: [
            if (busy) ...[
              SizedBox.square(
                dimension: 12,
                child: CircularProgressIndicator(strokeWidth: 1.6, color: palette.muted),
              ),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, color: palette.muted),
              ),
            ),
            if (actionLabel != null)
              TextButton(
                key: const ValueKey('collab-terminal-status-action'),
                onPressed: onAction,
                style: TextButton.styleFrom(
                  foregroundColor: palette.foreground,
                  backgroundColor: palette.keyBackground,
                  shape: const StadiumBorder(),
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  minimumSize: const Size(0, TerminalBar.keyHeight),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(actionLabel!, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
              ),
          ],
        ),
      ),
    );
  }
}

class _VendorExtraKeysRow extends StatelessWidget {
  const _VendorExtraKeysRow({required this.palette, required this.modifiers, required this.onKey});

  final ProviderTerminalPalette palette;
  final TerminalModifiers modifiers;
  final ValueChanged<TerminalExtraKey> onKey;

  static TextStyle _style(TerminalExtraKey key, Color color) => key.label.length == 1
      ? AppType.mono(size: 14.5, color: color, weight: FontWeight.w500, height: 1.2)
      : TextStyle(fontSize: 12, height: 1.2, fontWeight: FontWeight.w600, color: color);

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: TerminalBar.height,
      child: LayoutBuilder(
        builder: (context, constraints) {
          const count = 12;
          const minCell = 36.0;
          final available = constraints.maxWidth - 8;
          final fits = available / count >= minCell;
          final cell = fits ? math.min(available / count, TerminalBar.maxCell) : minCell;
          final row = ListenableBuilder(
            listenable: modifiers,
            builder: (context, _) => Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final key in TerminalExtraKey.values)
                  SizedBox(
                    width: cell,
                    height: TerminalBar.height,
                    child: _VendorKeyButton(
                      key: ValueKey('collab-terminal-key-${key.name}'),
                      palette: palette,
                      extraKey: key,
                      mode: switch (key) {
                        TerminalExtraKey.ctrl => modifiers.ctrl,
                        TerminalExtraKey.alt => modifiers.alt,
                        _ => ModifierMode.off,
                      },
                      onKey: (k) => k.isModifier ? modifiers.tap(k) : onKey(k),
                      onLock: key.isModifier ? () => modifiers.lock(key) : null,
                    ),
                  ),
              ],
            ),
          );
          if (fits) {
            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Center(child: row),
            );
          }
          return SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: row,
          );
        },
      ),
    );
  }
}

class _VendorKeyButton extends StatefulWidget {
  const _VendorKeyButton({
    super.key,
    required this.palette,
    required this.extraKey,
    required this.mode,
    required this.onKey,
    this.onLock,
  });

  final ProviderTerminalPalette palette;
  final TerminalExtraKey extraKey;
  final ModifierMode mode;
  final ValueChanged<TerminalExtraKey> onKey;
  final VoidCallback? onLock;

  @override
  State<_VendorKeyButton> createState() => _VendorKeyButtonState();
}

class _VendorKeyButtonState extends State<_VendorKeyButton> {
  bool _down = false;
  int? _pointer;
  Offset? _origin;
  Timer? _timer;
  bool _held = false;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _cancel() {
    _timer?.cancel();
    _timer = null;
    _pointer = null;
    _origin = null;
    if (_down && mounted) setState(() => _down = false);
  }

  @override
  Widget build(BuildContext context) {
    final key = widget.extraKey;
    final active = widget.mode != ModifierMode.off;
    final palette = widget.palette;
    final fg = active ? palette.background : palette.foreground;
    final fill = active ? palette.foreground : (_down ? palette.keyBackground : Colors.transparent);
    final label = key.icon != null
        ? Icon(key.icon, size: 18, color: fg)
        : Text(key.label, maxLines: 1, softWrap: false, style: _VendorExtraKeysRow._style(key, fg));
    return Semantics(
      button: true,
      toggled: key.isModifier ? active : null,
      label: key.semantics,
      excludeSemantics: true,
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (e) {
          if (_pointer != null) return;
          _pointer = e.pointer;
          _origin = e.position;
          _held = false;
          setState(() => _down = true);
          if (key.isModifier) {
            _timer = Timer(const Duration(milliseconds: 450), () {
              if (!mounted || _pointer != e.pointer) return;
              _held = true;
              widget.onLock?.call();
            });
          }
        },
        onPointerMove: (e) {
          if (e.pointer != _pointer) return;
          if (_origin != null && (e.position - _origin!).distance > kTouchSlop) _cancel();
        },
        onPointerUp: (e) {
          if (e.pointer != _pointer) return;
          final fire = !_held;
          _cancel();
          if (fire) widget.onKey(key);
        },
        onPointerCancel: (e) {
          if (e.pointer == _pointer) _cancel();
        },
        child: Center(
          child: AnimatedContainer(
            duration: AppMotion.of(context, AppMotion.press),
            height: 30,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            alignment: Alignment.center,
            decoration: ShapeDecoration(color: fill, shape: const StadiumBorder()),
            child: label,
          ),
        ),
      ),
    );
  }
}

class _VendorSelectionBar extends StatelessWidget {
  const _VendorSelectionBar({required this.palette, required this.onCopy, this.onPaste});

  final ProviderTerminalPalette palette;
  final VoidCallback onCopy;
  final VoidCallback? onPaste;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final style = TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: palette.foreground);
    Widget btn(String label, VoidCallback onTap) => InkWell(
      onTap: onTap,
      child: SizedBox(
        height: 36,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Center(child: Text(label, style: style)),
        ),
      ),
    );
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: palette.keyBackground,
        shape: StadiumBorder(side: BorderSide(color: palette.hairline, width: 0.75)),
      ),
      child: ClipPath(
        clipper: const ShapeBorderClipper(shape: StadiumBorder()),
        child: Material(
          type: MaterialType.transparency,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              btn(l10n.commonCopy, onCopy),
              if (onPaste != null) ...[
                Container(width: 0.5, height: 16, color: palette.hairline),
                btn(l10n.commonPaste, onPaste!),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _AnchorDelegate extends SingleChildLayoutDelegate {
  const _AnchorDelegate(this.anchor);

  final Offset anchor;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) => constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    const margin = 8.0;
    final maxLeft = size.width - childSize.width - margin;
    final left = (anchor.dx - childSize.width / 2).clamp(margin, maxLeft < margin ? margin : maxLeft);
    return Offset(left, anchor.dy);
  }

  @override
  bool shouldRelayout(_AnchorDelegate oldDelegate) => oldDelegate.anchor != anchor;
}
