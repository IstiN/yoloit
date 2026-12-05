import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:window_manager/legacy.dart'; // window_manager 0.6 moved the 0.5.x API here (deprecated bridge)
import 'package:yoloit/core/hotkeys/hotkey_registry.dart';
import 'package:yoloit/core/hotkeys/hotkeys.dart';
import 'package:yoloit/core/services/resource_monitor_service.dart';
import 'package:yoloit/core/services/resource_usage_report.dart';
import 'package:yoloit/core/session/session_prefs.dart';
import 'package:yoloit/core/utils/clipboard_utils.dart';
import 'package:yoloit/core/theme/app_color_scheme.dart';
import 'package:yoloit/features/board/bloc/board_cubit.dart';
import 'package:yoloit/features/board/bloc/board_state.dart';
import 'package:yoloit/features/board/model/board_models.dart';
import 'package:yoloit/features/board/model/terminal_panel_models.dart';
import 'package:yoloit/features/board/plugins/board_plugin_registry.dart';
import 'package:yoloit/features/board/ui/board_history_visibility.dart';
import 'package:yoloit/features/board/ui/board_view.dart';
import 'package:yoloit/features/editor/bloc/file_editor_cubit.dart';
import 'package:yoloit/features/editor/bloc/file_editor_state.dart';
import 'package:yoloit/features/editor/ui/file_editor_panel.dart';
import 'package:yoloit/features/review/bloc/review_cubit.dart';
import 'package:yoloit/features/review/ui/review_panel.dart';
import 'package:yoloit/features/runs/bloc/run_cubit.dart';
import 'package:yoloit/features/search/ui/file_search_overlay.dart';
import 'package:yoloit/features/settings/ui/settings_page.dart';
import 'package:yoloit/features/settings/ui/setup_guide_page.dart';
import 'package:yoloit/features/terminal/bloc/terminal_cubit.dart';
import 'package:yoloit/features/terminal/bloc/terminal_state.dart';
import 'package:yoloit/features/terminal/data/terminal_backend_service.dart';
import 'package:yoloit/features/terminal/models/agent_session.dart';
import 'package:yoloit/features/terminal/ui/terminal_panel.dart';
import 'package:yoloit/features/updates/data/update_service.dart';
import 'package:yoloit/features/updates/ui/update_banner.dart';
import 'package:yoloit/features/workspaces/bloc/workspace_cubit.dart';
import 'package:yoloit/features/workspaces/bloc/workspace_state.dart';
import 'package:yoloit/features/workspaces/ui/workspace_panel.dart';
import 'package:yoloit/ui/shell/board_title_bar.dart';
import 'package:yoloit/ui/widgets/activity_rail.dart';
import 'package:yoloit/ui/widgets/panel_shell.dart';
import 'package:yoloit/ui/widgets/panel_visibility.dart';

class MainShell extends StatefulWidget {
  const MainShell({super.key});

  /// Forces the legacy four-pane canvas in tests — session restore always
  /// maps to Board View, so the panes layout is otherwise unreachable.
  @visibleForTesting
  static bool debugForcePanesCanvas = false;

  @override
  State<MainShell> createState() => _MainShellState();
}

/// Test seams for the silent auto-update flow so widget tests can drive
/// `_MainShellState._autoCheckForUpdate` without network or installer I/O.
@visibleForTesting
class AutoUpdateTestHooks {
  const AutoUpdateTestHooks._();

  /// Overrides [UpdateService.isDevBuild] (always true in debug test runs).
  static bool? isDevBuildOverride;

  /// Overrides [UpdateService.checkForUpdate].
  static Future<UpdateCheckResult> Function()? checkForUpdateOverride;

  /// Overrides [UpdateService.downloadAndPrepare].
  static Future<String?> Function(
    UpdateInfo info, {
    required void Function(double? progress, String status) onProgress,
  })?
  downloadAndPrepareOverride;
}

enum _CanvasMode { panes, board }

/// Open ↔ closed toggle used by the panel hotkey actions.
@visibleForTesting
PanelVisibility toggledPanelVisibility(PanelVisibility current) {
  return current == PanelVisibility.open
      ? PanelVisibility.closed
      : PanelVisibility.open;
}

class _MainShellState extends State<MainShell> with WindowListener {
  final _workspacePanelKey = GlobalKey<WorkspacePanelState>();
  final _terminalFocusNode = FocusNode();
  PanelVisibility _workspaceVis = PanelVisibility.open;
  PanelVisibility _agentsVis = PanelVisibility.open;
  PanelVisibility _fileTreeVis = PanelVisibility.open;
  SessionSnapshot? _sessionSnapshot;
  _CanvasMode _canvasMode = _CanvasMode.board;

  // ── Silent auto-update state ───────────────────────────────────────────────
  UpdateInfo? _updateInfo;
  AutoUpdatePhase? _updatePhase; // null = no banner
  double? _updateProgress;
  String _updateStatus = '';
  String? _updateLaunchToken;

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    _loadSessionAndInit();
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    _terminalFocusNode.dispose();
    super.dispose();
  }

  // Slow down the resource monitor (several `ps`/`sysctl` spawns per poll)
  // while the window is not focused.
  @override
  void onWindowBlur() => ResourceMonitorService.instance.setInteractive(false);

  @override
  void onWindowFocus() => ResourceMonitorService.instance.setInteractive(true);

  Future<void> _loadSessionAndInit() async {
    final snap = await SessionPrefs.load();
    if (!mounted) return;
    setState(() {
      _workspaceVis = snap.workspaceVis;
      _agentsVis = snap.agentsVis;
      _fileTreeVis = snap.fileTreeVis;
      _sessionSnapshot = snap;
      // Restore last canvas mode (default: board so the last board opens automatically).
      // Legacy "mindMap" values are intentionally folded into Board View.
      _canvasMode = switch (snap.canvasMode) {
        'board' => _CanvasMode.board,
        'mindMap' => _CanvasMode.board,
        _ => _CanvasMode.board,
      };
      if (MainShell.debugForcePanesCanvas) _canvasMode = _CanvasMode.panes;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // Initialize terminal services (no sessions yet — workspace listener will load them)
      context.read<TerminalCubit>().initialize();
      context.read<BoardCubit?>()?.load();
      // Load workspaces — BlocListener in _BottomPanel will pick up active workspace
      context.read<WorkspaceCubit>().load();
      // NOTE: do NOT requestFocus on _terminalFocusNode here — TerminalWidget
      // auto-focuses its own xterm FocusNode via autofocus + _requestFocusAfterFrame.
      // Calling requestFocus on the panel node would steal focus from xterm,
      // breaking keyboard input in the terminal.
      // Show setup wizard on first launch
      Future.delayed(const Duration(milliseconds: 800), () {
        if (mounted) SetupGuidePage.showIfFirstLaunch(context);
      });
      // Auto-check for updates (once per day max)
      Future.delayed(const Duration(seconds: 3), _autoCheckForUpdate);
    });
  }

  Future<void> _autoCheckForUpdate() async {
    if (!mounted) return;
    if (AutoUpdateTestHooks.isDevBuildOverride ?? UpdateService.isDevBuild) {
      return;
    }

    final autoEnabled = await SessionPrefs.isAutoUpdateCheckEnabled();
    if (!autoEnabled) return;

    if (!await _isUpdateCheckDue()) return;

    final check =
        AutoUpdateTestHooks.checkForUpdateOverride ??
        UpdateService.checkForUpdate;
    final result = await check();
    if (!mounted || result.status != UpdateCheckStatus.available) return;

    await _downloadUpdate(result.info!);
  }

  /// Throttle: at most once per 24 hours
  Future<bool> _isUpdateCheckDue() async {
    final lastMs = await SessionPrefs.getLastUpdateCheckMs();
    if (lastMs == null) return true;
    final elapsed = DateTime.now().millisecondsSinceEpoch - lastMs;
    return elapsed >= const Duration(hours: 24).inMilliseconds;
  }

  /// Found an update — start silent download immediately
  Future<void> _downloadUpdate(UpdateInfo info) async {
    setState(() {
      _updateInfo = info;
      _updatePhase = AutoUpdatePhase.downloading;
      _updateProgress = null;
      _updateStatus = '';
    });

    try {
      final download =
          AutoUpdateTestHooks.downloadAndPrepareOverride ??
          UpdateService.downloadAndPrepare;
      final token = await download(info, onProgress: _onUpdateDownloadProgress);

      if (!mounted) return;
      setState(() {
        _updateLaunchToken = token;
        _updatePhase = AutoUpdatePhase.ready;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _updateStatus = e.toString().replaceFirst('Exception: ', '');
          _updatePhase = AutoUpdatePhase.error;
        });
      }
    }
  }

  void _onUpdateDownloadProgress(double? progress, String status) {
    if (!mounted) return;
    setState(() {
      _updateProgress = progress;
      _updateStatus = status;
      _updatePhase = progress == null
          ? AutoUpdatePhase.installing
          : AutoUpdatePhase.downloading;
    });
  }

  void _openFileSearch() {
    showFileSearch(context, onFileOpened: () {});
  }

  void _setPanelVis(String panelId, PanelVisibility v) {
    setState(() {
      switch (panelId) {
        case 'workspace':
          _workspaceVis = v;
        case 'agents':
          _agentsVis = v;
        case 'filetree':
          _fileTreeVis = v;
      }
    });
    SessionPrefs.savePanelVis(panelId, v);
  }

  void _previousTab() {
    final cubit = context.read<TerminalCubit>();
    final state = cubit.state;
    if (state is TerminalLoaded && state.sessions.isNotEmpty) {
      final prev =
          (state.activeIndex - 1 + state.sessions.length) %
          state.sessions.length;
      cubit.switchTab(prev);
    }
  }

  void _nextTab() {
    final cubit = context.read<TerminalCubit>();
    final state = cubit.state;
    if (state is TerminalLoaded && state.sessions.isNotEmpty) {
      final next = (state.activeIndex + 1) % state.sessions.length;
      cubit.switchTab(next);
    }
  }

  void _closeTab() {
    final cubit = context.read<TerminalCubit>();
    final state = cubit.state;
    if (state is TerminalLoaded && state.sessions.isNotEmpty) {
      final session = state.sessions[state.activeIndex];
      cubit.closeSession(session.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return ListenableBuilder(
      listenable: HotkeyRegistry.instance,
      builder: (context, _) => Shortcuts(
        shortcuts: HotkeyRegistry.instance.shortcuts,
        child: Actions(
          actions: _buildActions(context),
          child: BlocListener<TerminalCubit, TerminalState>(
            listenWhen: (prev, curr) {
              if (curr is! TerminalLoaded) return false;
              return curr.requestOpenPanel;
            },
            listener: (context, state) {
              if (state is! TerminalLoaded || !state.requestOpenPanel) {
                return;
              }
              _setPanelVis('agents', PanelVisibility.open);
            },
            child: Focus(
              autofocus: true,
              child: Scaffold(
                backgroundColor: colors.background,
                body: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildTitleBar(),
                    ..._updateBannerSection(),
                    _buildRuntimeRestartBanner(),
                    _buildCanvasArea(),
                  ],
                ),
              ),
            ),
          ),
        ),
      ), // Shortcuts
    ); // ListenableBuilder
  }

  Map<Type, Action<Intent>> _buildActions(BuildContext context) {
    return {
      PreviousAgentTabIntent: CallbackAction<PreviousAgentTabIntent>(
        onInvoke: (_) => _previousTab(),
      ),
      NextAgentTabIntent: CallbackAction<NextAgentTabIntent>(
        onInvoke: (_) => _nextTab(),
      ),
      CloseTerminalTabIntent: CallbackAction<CloseTerminalTabIntent>(
        onInvoke: (_) => _closeTab(),
      ),
      ToggleWorkspacePanelIntent: CallbackAction<ToggleWorkspacePanelIntent>(
        onInvoke: (_) {
          _setPanelVis('workspace', toggledPanelVisibility(_workspaceVis));
          return null;
        },
      ),
      ToggleTerminalPanelIntent: CallbackAction<ToggleTerminalPanelIntent>(
        onInvoke: (_) {
          _setPanelVis('agents', toggledPanelVisibility(_agentsVis));
          return null;
        },
      ),
      ToggleReviewPanelIntent: CallbackAction<ToggleReviewPanelIntent>(
        onInvoke: (_) {
          _setPanelVis('filetree', toggledPanelVisibility(_fileTreeVis));
          return null;
        },
      ),
      FocusTerminalIntent: CallbackAction<FocusTerminalIntent>(
        onInvoke: (_) {
          // Focus the panel scope then immediately descend to the xterm widget
          // so Cmd+` brings keyboard focus to the actual terminal, not just its container.
          _terminalFocusNode.requestFocus();
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            final scope = FocusScope.of(context);
            if (scope.focusedChild == _terminalFocusNode ||
                _terminalFocusNode.hasFocus) {
              FocusTraversalGroup.maybeOf(context)?.next(_terminalFocusNode);
            }
          });
          return null;
        },
      ),
      OpenSettingsIntent: CallbackAction<OpenSettingsIntent>(
        onInvoke: (_) => SettingsPage.show(context),
      ),
      OpenFileSearchIntent: CallbackAction<OpenFileSearchIntent>(
        onInvoke: (_) => _openFileSearch(),
      ),
    };
  }

  Widget _buildTitleBar() {
    return ValueListenableBuilder<bool>(
      valueListenable: boardHistoryVisibility,
      builder: (context, historyActive, _) => BoardTitleBar(
        onSettings: () => SettingsPage.show(context),
        onDragStart: () => windowManager.startDragging(),
        trailing: const _ResourceChip(),
        onHistory: () =>
            boardHistoryVisibility.value = !boardHistoryVisibility.value,
        historyActive: historyActive,
        onUndo: () => BoardUndoRedo.undo?.call(),
        onRedo: () => BoardUndoRedo.redo?.call(),
        afterSettings:
            defaultTargetPlatform == TargetPlatform.windows ||
                defaultTargetPlatform == TargetPlatform.linux
            ? const _WindowControls()
            : null,
      ),
    );
  }

  List<Widget> _updateBannerSection() {
    if (_updatePhase == null || _updateInfo == null) return const [];
    return [
      AutoUpdateBanner(
        info: _updateInfo!,
        phase: _updatePhase!,
        progress: _updateProgress,
        status: _updateStatus,
        launchToken: _updateLaunchToken,
        onDismiss: () {
          if (mounted) setState(() => _updatePhase = null);
        },
      ),
    ];
  }

  Widget _buildRuntimeRestartBanner() {
    return ValueListenableBuilder<bool>(
      valueListenable: TerminalBackendService.instance.runtimeUpdateRequired,
      builder: (context, required, _) {
        if (!required) return const SizedBox.shrink();
        return _RuntimeRestartBanner(
          onRestart: () async {
            try {
              await TerminalBackendService.instance.restartRuntime();
            } catch (e) {
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('Failed to restart runtime: $e')),
                );
              }
            }
          },
        );
      },
    );
  }

  Widget _buildCanvasArea() {
    return Expanded(
      child: _canvasMode == _CanvasMode.board
          ? const BoardView()
          : _FourPaneLayout(
              workspacePanelKey: _workspacePanelKey,
              terminalFocusNode: _terminalFocusNode,
              workspaceVis: _workspaceVis,
              agentsVis: _agentsVis,
              fileTreeVis: _fileTreeVis,
              initialSnapshot: _sessionSnapshot,
              onSetPanelVis: _setPanelVis,
            ),
    );
  }
}

/// 4-pane layout: [Workspace] [Terminal] [FileEditor?] [ReviewPanel?]
/// FileEditor appears when a file is open.
class _FourPaneLayout extends StatefulWidget {
  const _FourPaneLayout({
    required this.workspacePanelKey,
    required this.terminalFocusNode,
    required this.workspaceVis,
    required this.agentsVis,
    required this.fileTreeVis,
    required this.onSetPanelVis,
    this.initialSnapshot,
  });

  final GlobalKey<WorkspacePanelState> workspacePanelKey;
  final FocusNode terminalFocusNode;
  final PanelVisibility workspaceVis;
  final PanelVisibility agentsVis;
  final PanelVisibility fileTreeVis;
  final void Function(String panelId, PanelVisibility v) onSetPanelVis;
  final SessionSnapshot? initialSnapshot;

  @override
  State<_FourPaneLayout> createState() => _FourPaneLayoutState();
}

class _FourPaneLayoutState extends State<_FourPaneLayout> {
  late double _workspaceWidth;
  late double _editorWidth;
  late double _reviewWidth;

  // Vertical heights (null = fill all available space)
  double? _agentsHeight;
  double? _editorHeight;
  double? _reviewHeight;

  static const _minWidth = 160.0;
  static const _minHeight = 120.0;

  @override
  void initState() {
    super.initState();
    final s = widget.initialSnapshot;
    _workspaceWidth = s?.workspaceWidth ?? 260;
    _editorWidth = s?.editorWidth ?? 480;
    _reviewWidth = s?.reviewWidth ?? 360;
    _agentsHeight = s?.agentsHeight;
    _editorHeight = s?.editorHeight;
    _reviewHeight = s?.reviewHeight;
  }

  @override
  void dispose() {
    super.dispose();
  }

  static const _kPanelDuration = Duration(milliseconds: 200);
  static const _kPanelCurve = Curves.easeInOut;

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<FileEditorCubit, FileEditorState>(
      builder: (context, editorState) {
        final mutedColor = context.appColors.textMuted;
        final showWorkspace = widget.workspaceVis == PanelVisibility.open;
        final workspaceCollapsed =
            widget.workspaceVis == PanelVisibility.collapsed;
        final showAgents = widget.agentsVis == PanelVisibility.open;
        final agentsCollapsed = widget.agentsVis == PanelVisibility.collapsed;
        final showEditor = editorState.isVisible;
        final showFileTree = widget.fileTreeVis == PanelVisibility.open;
        final fileTreeCollapsed =
            widget.fileTreeVis == PanelVisibility.collapsed;
        final leftRailVisible = workspaceCollapsed || agentsCollapsed;
        final rightRailVisible = fileTreeCollapsed;

        return LayoutBuilder(
          builder: (context, constraints) {
            final totalWidth = constraints.maxWidth;
            final totalHeight = constraints.maxHeight;

            return Row(
              children: [
                // Left ActivityRail (workspace or agents collapsed)
                _buildLeftRail(
                  leftRailVisible: leftRailVisible,
                  workspaceCollapsed: workspaceCollapsed,
                  agentsCollapsed: agentsCollapsed,
                  mutedColor: mutedColor,
                ),

                // Workspace panel (slides in/out)
                _buildWorkspacePanel(showWorkspace, mutedColor),

                // Workspace divider (slides out with panel)
                _buildWorkspaceDivider(showWorkspace, totalWidth),

                // Agents panel (fills remaining, fades when collapsed)
                ..._agentsSection(showAgents, agentsCollapsed, totalHeight),

                // File Editor
                ..._editorSection(
                  showEditor: showEditor,
                  showAgents: showAgents,
                  totalWidth: totalWidth,
                  totalHeight: totalHeight,
                ),

                // File tree divider (slides out with panel)
                _buildFileTreeDivider(showFileTree, totalWidth),

                // File tree panel (slides in/out)
                _buildFileTreePanel(showFileTree, totalHeight),

                // Right ActivityRail (file tree collapsed)
                _buildRightRail(rightRailVisible),

                ..._emptyStateSection(
                  showAgents: showAgents,
                  agentsCollapsed: agentsCollapsed,
                  showEditor: showEditor,
                  showFileTree: showFileTree,
                ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildLeftRail({
    required bool leftRailVisible,
    required bool workspaceCollapsed,
    required bool agentsCollapsed,
    required Color mutedColor,
  }) {
    return AnimatedSize(
      duration: _kPanelDuration,
      curve: _kPanelCurve,
      clipBehavior: Clip.hardEdge,
      child: SizedBox(
        width: leftRailVisible ? 32 : 0,
        child: leftRailVisible
            ? ActivityRail(
                side: ActivityRailSide.left,
                items: [
                  if (workspaceCollapsed)
                    ActivityRailItem(
                      iconWidget: SvgPicture.asset(
                        'assets/images/yoloit_mark.svg',
                        colorFilter: ColorFilter.mode(
                          mutedColor,
                          BlendMode.srcIn,
                        ),
                      ),
                      tooltip: 'Expand Workspaces',
                      onTap: () => widget.onSetPanelVis(
                        'workspace',
                        PanelVisibility.open,
                      ),
                    ),
                  if (agentsCollapsed)
                    ActivityRailItem(
                      icon: Icons.terminal,
                      tooltip: 'Expand Agents',
                      onTap: () =>
                          widget.onSetPanelVis('agents', PanelVisibility.open),
                    ),
                ],
              )
            : const SizedBox.shrink(),
      ),
    );
  }

  Widget _buildWorkspacePanel(bool showWorkspace, Color mutedColor) {
    return AnimatedSize(
      duration: _kPanelDuration,
      curve: _kPanelCurve,
      clipBehavior: Clip.hardEdge,
      child: SizedBox(
        width: showWorkspace ? _workspaceWidth : 0,
        child: showWorkspace
            ? SizedBox(
                width: _workspaceWidth,
                child: PanelShell(
                  title: 'WORKSPACES',
                  iconWidget: SvgPicture.asset(
                    'assets/images/yoloit_mark.svg',
                    colorFilter: ColorFilter.mode(mutedColor, BlendMode.srcIn),
                  ),
                  actions: [
                    PanelActionBtn(
                      icon: Icons.add,
                      tooltip: 'Add workspace',
                      onTap: () =>
                          widget.workspacePanelKey.currentState?.addWorkspace(),
                    ),
                  ],
                  onCollapse: () => widget.onSetPanelVis(
                    'workspace',
                    PanelVisibility.collapsed,
                  ),
                  collapseIcon: Icons.keyboard_arrow_left,
                  onClose: () =>
                      widget.onSetPanelVis('workspace', PanelVisibility.closed),
                  child: WorkspacePanel(key: widget.workspacePanelKey),
                ),
              )
            : const SizedBox.shrink(),
      ),
    );
  }

  Widget _buildWorkspaceDivider(bool showWorkspace, double totalWidth) {
    return AnimatedSize(
      duration: _kPanelDuration,
      curve: _kPanelCurve,
      clipBehavior: Clip.hardEdge,
      child: SizedBox(
        width: showWorkspace ? 4 : 0,
        child: showWorkspace
            ? _Divider(
                onDrag: (dx) {
                  setState(
                    () => _workspaceWidth = (_workspaceWidth + dx).clamp(
                      _minWidth,
                      totalWidth / 3,
                    ),
                  );
                  SessionPrefs.saveWorkspaceWidth(_workspaceWidth);
                },
              )
            : const SizedBox.shrink(),
      ),
    );
  }

  List<Widget> _agentsSection(
    bool showAgents,
    bool agentsCollapsed,
    double totalHeight,
  ) {
    if (!fourPaneAgentsSectionPresent(showAgents, agentsCollapsed)) {
      return const [];
    }
    return [
      Expanded(
        child: AnimatedOpacity(
          duration: _kPanelDuration,
          curve: _kPanelCurve,
          opacity: showAgents ? 1.0 : 0.0,
          child: Focus(
            focusNode: widget.terminalFocusNode,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: PanelShell(
                    title: 'AGENTS',
                    icon: Icons.terminal,
                    onCollapse: () => widget.onSetPanelVis(
                      'agents',
                      PanelVisibility.collapsed,
                    ),
                    collapseIcon: Icons.keyboard_arrow_left,
                    onClose: () =>
                        widget.onSetPanelVis('agents', PanelVisibility.closed),
                    child: const _AgentsContent(),
                  ),
                ),
                _HorizontalDivider(
                  onDrag: (dy) {
                    setState(
                      () =>
                          _agentsHeight = ((_agentsHeight ?? totalHeight) + dy)
                              .clamp(_minHeight, totalHeight - 40),
                    );
                    SessionPrefs.saveAgentsHeight(_agentsHeight);
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    ];
  }

  List<Widget> _editorSection({
    required bool showEditor,
    required bool showAgents,
    required double totalWidth,
    required double totalHeight,
  }) {
    if (!showEditor) return const [];
    if (showAgents) {
      return [
        _Divider(
          onDrag: (dx) {
            setState(
              () => _editorWidth = (_editorWidth - dx).clamp(
                _minWidth,
                totalWidth / 2,
              ),
            );
            SessionPrefs.saveEditorWidth(_editorWidth);
          },
        ),
        SizedBox(width: _editorWidth, child: _buildEditorContent(totalHeight)),
      ];
    }
    return [Expanded(child: _buildEditorContent(totalHeight))];
  }

  Widget _buildEditorContent(double totalHeight) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: PanelShell(
            title: 'EDITOR',
            icon: Icons.code,
            onClose: () => context.read<FileEditorCubit>().hidePanel(),
            child: const FileEditorPanel(),
          ),
        ),
        _HorizontalDivider(
          onDrag: (dy) {
            setState(
              () => _editorHeight = ((_editorHeight ?? totalHeight) + dy).clamp(
                _minHeight,
                totalHeight - 40,
              ),
            );
            SessionPrefs.saveEditorHeight(_editorHeight);
          },
        ),
      ],
    );
  }

  Widget _buildFileTreeDivider(bool showFileTree, double totalWidth) {
    return AnimatedSize(
      duration: _kPanelDuration,
      curve: _kPanelCurve,
      clipBehavior: Clip.hardEdge,
      child: SizedBox(
        width: showFileTree ? 4 : 0,
        child: showFileTree
            ? _Divider(
                onDrag: (dx) {
                  setState(
                    () => _reviewWidth = (_reviewWidth - dx).clamp(
                      _minWidth,
                      totalWidth / 2,
                    ),
                  );
                  SessionPrefs.saveReviewWidth(_reviewWidth);
                },
              )
            : const SizedBox.shrink(),
      ),
    );
  }

  Widget _buildFileTreePanel(bool showFileTree, double totalHeight) {
    return AnimatedSize(
      duration: _kPanelDuration,
      curve: _kPanelCurve,
      clipBehavior: Clip.hardEdge,
      child: SizedBox(
        width: showFileTree ? _reviewWidth : 0,
        child: showFileTree
            ? SizedBox(
                width: _reviewWidth,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: PanelShell(
                        title: 'FILE TREE',
                        icon: Icons.account_tree,
                        onCollapse: () => widget.onSetPanelVis(
                          'filetree',
                          PanelVisibility.collapsed,
                        ),
                        collapseIcon: Icons.keyboard_arrow_right,
                        onClose: () => widget.onSetPanelVis(
                          'filetree',
                          PanelVisibility.closed,
                        ),
                        child: const ReviewPanel(),
                      ),
                    ),
                    _HorizontalDivider(
                      onDrag: (dy) {
                        setState(
                          () => _reviewHeight =
                              ((_reviewHeight ?? totalHeight) + dy).clamp(
                                _minHeight,
                                totalHeight - 40,
                              ),
                        );
                        SessionPrefs.saveReviewHeight(_reviewHeight);
                      },
                    ),
                  ],
                ),
              )
            : const SizedBox.shrink(),
      ),
    );
  }

  Widget _buildRightRail(bool rightRailVisible) {
    return AnimatedSize(
      duration: _kPanelDuration,
      curve: _kPanelCurve,
      clipBehavior: Clip.hardEdge,
      child: SizedBox(
        width: rightRailVisible ? 32 : 0,
        child: rightRailVisible
            ? ActivityRail(
                side: ActivityRailSide.right,
                items: [
                  ActivityRailItem(
                    icon: Icons.account_tree,
                    tooltip: 'Expand File Tree',
                    onTap: () =>
                        widget.onSetPanelVis('filetree', PanelVisibility.open),
                  ),
                ],
              )
            : const SizedBox.shrink(),
      ),
    );
  }

  List<Widget> _emptyStateSection({
    required bool showAgents,
    required bool agentsCollapsed,
    required bool showEditor,
    required bool showFileTree,
  }) {
    if (!fourPaneShowsEmptyState(
      showAgents: showAgents,
      agentsCollapsed: agentsCollapsed,
      showEditor: showEditor,
      showFileTree: showFileTree,
    )) {
      return const [];
    }
    return [const Expanded(child: SizedBox.shrink())];
  }
}

/// The agents pane is present when it is open or collapsed into the rail.
@visibleForTesting
bool fourPaneAgentsSectionPresent(bool showAgents, bool agentsCollapsed) {
  return showAgents || agentsCollapsed;
}

/// The filler pane only shows when every other pane is fully closed
/// (a collapsed pane still occupies the activity rail).
@visibleForTesting
bool fourPaneShowsEmptyState({
  required bool showAgents,
  required bool agentsCollapsed,
  required bool showEditor,
  required bool showFileTree,
}) {
  return !showAgents && !agentsCollapsed && !showEditor && !showFileTree;
}

/// Content of the Agents panel: listens to workspace changes and hosts TerminalPanel.
class _AgentsContent extends StatelessWidget {
  const _AgentsContent();

  @override
  Widget build(BuildContext context) {
    return MultiBlocListener(
      listeners: [
        BlocListener<WorkspaceCubit, WorkspaceState>(
          listenWhen: agentsWorkspaceListenWhen,
          listener: handleAgentWorkspaceChanged,
        ),
        BlocListener<TerminalCubit, TerminalState>(
          listenWhen: agentsSessionListenWhen,
          listener: handleAgentSessionChanged,
        ),
      ],
      child: const TerminalPanel(),
    );
  }
}

/// Workspace switch trigger: fire when a workspace becomes active or the
/// active workspace id changes.
@visibleForTesting
bool agentsWorkspaceListenWhen(WorkspaceState prev, WorkspaceState curr) {
  if (curr is! WorkspaceLoaded) return false;
  if (prev is! WorkspaceLoaded) return true;
  return prev.activeWorkspaceId != curr.activeWorkspaceId &&
      curr.activeWorkspaceId != null;
}

/// Session switch trigger: fire on the first loaded state and whenever the
/// active session id changes.
@visibleForTesting
bool agentsSessionListenWhen(TerminalState prev, TerminalState curr) {
  if (curr is! TerminalLoaded) return false;
  if (prev is! TerminalLoaded) return true;
  return prev.activeSession?.id != curr.activeSession?.id;
}

/// Workspace switch: reinitialize terminal, run, review, editor.
@visibleForTesting
void handleAgentWorkspaceChanged(BuildContext context, WorkspaceState state) {
  if (state is! WorkspaceLoaded) return;
  final wsId = state.activeWorkspaceId;
  if (wsId == null) return;
  final ws = state.workspaces.firstWhere(
    (w) => w.id == wsId,
    orElse: () => state.workspaces.first,
  );
  context.read<TerminalCubit>().setActiveWorkspace(
    workspaceId: wsId,
    workspacePath: ws.workspaceDir,
    workspacePaths: ws.paths,
  );
  context.read<RunCubit>().loadForWorkspace(ws.path);
  context.read<ReviewCubit>().loadWorkspace(ws.paths, workspaceId: wsId);
  context.read<FileEditorCubit>().setWorkspace(wsId);
}

/// Session switch: sync file tree and editor tabs to the active session.
@visibleForTesting
void handleAgentSessionChanged(BuildContext context, TerminalState state) {
  if (state is! TerminalLoaded) return;
  final session = state.activeSession;
  if (session == null) return;
  final paths = resolveSessionPaths(
    context.read<WorkspaceCubit>().state,
    session,
  );
  context.read<ReviewCubit>().loadSession(paths, session.id);
  context.read<FileEditorCubit>().setSession(session.id);
  // Reload run configs for the session's active worktree path so
  // each session/worktree shows its own configurations and run history.
  if (paths.isNotEmpty) {
    context.read<RunCubit>().loadForWorkspace(paths.first);
  }
}

/// Resolve file tree paths: worktreeContexts values if set, else workspace paths.
@visibleForTesting
List<String> resolveSessionPaths(WorkspaceState wsState, AgentSession session) {
  final worktreeContexts = session.worktreeContexts;
  if (worktreeContexts != null && worktreeContexts.isNotEmpty) {
    return worktreeContexts.values.toList();
  }
  if (wsState is WorkspaceLoaded && wsState.activeWorkspaceId != null) {
    final ws = wsState.workspaces.firstWhere(
      (w) => w.id == wsState.activeWorkspaceId,
      orElse: () => wsState.workspaces.first,
    );
    return ws.paths;
  }
  return [];
}

/// Thin draggable divider between panes.
class _Divider extends StatefulWidget {
  const _Divider({required this.onDrag});
  final ValueChanged<double> onDrag;

  @override
  State<_Divider> createState() => _DividerState();
}

class _DividerState extends State<_Divider> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragUpdate: (d) => widget.onDrag(d.delta.dx),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          width: 4,
          color: _hovering ? colors.primary.withAlpha(120) : colors.divider,
        ),
      ),
    );
  }
}

/// Thin horizontal draggable divider at the bottom of a pane for vertical resize.
class _HorizontalDivider extends StatefulWidget {
  const _HorizontalDivider({required this.onDrag});
  final ValueChanged<double> onDrag;

  @override
  State<_HorizontalDivider> createState() => _HorizontalDividerState();
}

class _HorizontalDividerState extends State<_HorizontalDivider> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return MouseRegion(
      cursor: SystemMouseCursors.resizeRow,
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onVerticalDragUpdate: (d) => widget.onDrag(d.delta.dy),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          height: 4,
          color: _hovering ? colors.primary.withAlpha(120) : colors.divider,
        ),
      ),
    );
  }
}

/// Custom minimize / maximize / close buttons for platforms where
/// [TitleBarStyle.hidden] removes the native window chrome (Windows, Linux).
class _WindowControls extends StatefulWidget {
  const _WindowControls();

  @override
  State<_WindowControls> createState() => _WindowControlsState();
}

class _WindowControlsState extends State<_WindowControls> with WindowListener {
  bool _isMaximized = false;

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    windowManager.isMaximized().then((v) {
      if (mounted) setState(() => _isMaximized = v);
    });
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
  }

  @override
  void onWindowMaximize() => setState(() => _isMaximized = true);
  @override
  void onWindowUnmaximize() => setState(() => _isMaximized = false);

  Future<void> _toggleMaximize() async {
    if (await windowManager.isMaximized()) {
      await windowManager.unmaximize();
    } else {
      await windowManager.maximize();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _WinBtn(
          icon: Icons.remove,
          tooltip: 'Minimize',
          onTap: () => windowManager.minimize(),
        ),
        _WinBtn(
          icon: _isMaximized ? Icons.filter_none : Icons.crop_square,
          tooltip: _isMaximized ? 'Restore' : 'Maximize',
          onTap: _toggleMaximize,
        ),
        _WinBtn(
          icon: Icons.close,
          tooltip: 'Close',
          isClose: true,
          onTap: () => windowManager.close(),
        ),
      ],
    );
  }
}

class _WinBtn extends StatefulWidget {
  const _WinBtn({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.isClose = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool isClose;

  @override
  State<_WinBtn> createState() => _WinBtnState();
}

class _WinBtnState extends State<_WinBtn> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final secondaryColor =
        Theme.of(context).textTheme.bodyMedium?.color ??
        Theme.of(context).colorScheme.onSurface;
    final colors = context.appColors;
    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: Container(
            width: 46,
            height: 44,
            color: _hovered
                ? winBtnHoverColor(isClose: widget.isClose, colors: colors)
                : Colors.transparent,
            child: Icon(
              widget.icon,
              size: 14,
              color: winBtnIconColor(
                hovered: _hovered,
                isClose: widget.isClose,
                colors: colors,
                fallbackColor: secondaryColor,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Hover background for a window control button: red for close, subtle
/// muted wash otherwise.
@visibleForTesting
Color winBtnHoverColor({
  required bool isClose,
  required AppColorScheme colors,
}) {
  return isClose ? colors.statusError : colors.textMuted.withAlpha(40);
}

/// Icon color for a window control button: highlighted only when the close
/// button is hovered.
@visibleForTesting
Color winBtnIconColor({
  required bool hovered,
  required bool isClose,
  required AppColorScheme colors,
  required Color fallbackColor,
}) {
  return hovered && isClose ? colors.textPrimary : fallbackColor;
}

// ── Resource Monitor Chip ────────────────────────────────────────────────────

class _ResourceChip extends StatefulWidget {
  const _ResourceChip();

  @override
  State<_ResourceChip> createState() => _ResourceChipState();
}

class _ResourceChipState extends State<_ResourceChip> {
  ResourceSnapshot _snap = ResourceMonitorService.instance.current;
  late final StreamSubscription<ResourceSnapshot> _sub;

  OverlayEntry? _overlay;

  @override
  void initState() {
    super.initState();
    _sub = ResourceMonitorService.instance.stream.listen((s) {
      if (mounted) setState(() => _snap = s);
    });
  }

  @override
  void dispose() {
    _overlay?.remove(); // remove overlay BEFORE cancelling subscription
    _overlay = null;
    _sub.cancel();
    super.dispose();
  }

  void _toggle(BuildContext context) {
    if (_overlay != null) {
      _overlay!.remove();
      _overlay = null;
      return;
    }
    final boardCubit = context.read<BoardCubit>();
    final box = context.findRenderObject()! as RenderBox;
    final offset = box.localToGlobal(Offset.zero);
    _overlay = OverlayEntry(
      builder: (_) => BlocProvider.value(
        value: boardCubit,
        child: _ResourcePanel(
          boardCubit: boardCubit,
          snapshot: _snap,
          messengerContext: context,
          position: Offset(
            offset.dx - 260 + box.size.width,
            offset.dy + box.size.height + 4,
          ),
          onClose: () {
            _overlay?.remove();
            _overlay = null;
          },
        ),
      ),
    );
    Overlay.of(context).insert(_overlay!);
  }

  @override
  Widget build(BuildContext context) {
    final mem = formatBytes(_snap.totalMemoryBytes);
    final cpu = _snap.totalCpuPercent;
    final colors = context.appColors;
    final textColor = context.appColors.textMuted;
    return GestureDetector(
      onTap: () => _toggle(context),
      child: Container(
        height: 24,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: colors.surface.withAlpha(128),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: colors.border.withAlpha(153)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.memory, size: 12, color: colors.primary),
            const SizedBox(width: 5),
            Text(
              '${cpu.toStringAsFixed(1)}%  $mem',
              style: TextStyle(
                color: textColor,
                fontSize: 11,
                fontFamily: 'monospace',
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ResourcePanel extends StatefulWidget {
  const _ResourcePanel({
    required this.boardCubit,
    required this.snapshot,
    required this.messengerContext,
    required this.position,
    required this.onClose,
  });
  final BoardCubit boardCubit;
  final ResourceSnapshot snapshot;
  final BuildContext messengerContext;
  final Offset position;
  final VoidCallback onClose;

  @override
  State<_ResourcePanel> createState() => _ResourcePanelState();
}

class _ResourcePanelState extends State<_ResourcePanel> {
  late ResourceSnapshot _snap = widget.snapshot;
  late final StreamSubscription<ResourceSnapshot> _sub;

  @override
  void initState() {
    super.initState();
    _sub = ResourceMonitorService.instance.stream.listen((s) {
      if (mounted) setState(() => _snap = s);
    });
  }

  @override
  void dispose() {
    _sub.cancel();
    super.dispose();
  }

  Future<void> _copyDiagnosticReport() async {
    final monitorService = ResourceMonitorService.instance;
    final boards = widget.boardCubit.state;
    final activeBoard = boards.activeBoard;
    final scope = monitorService.scope;
    final registeredPids = monitorService.registeredPids;
    final registeredSessions = _snap.sessions
        .where((s) => registeredPids.contains(s.pid))
        .map((s) => enrichResourceSessionFromBoards(s, boards.boards))
        .where((s) => shouldShowYoloitResourceSession(s, scope))
        .toList();
    final agentSessions = _snap.sessions
        .where((s) => !registeredPids.contains(s.pid))
        .toList();

    final typeCounts = resourcePanelTypeCounts(activeBoard?.panels ?? const []);
    final labeledTypes = <String, int>{
      for (final entry in typeCounts.entries)
        resourcePanelTypeLabel(entry.key): entry.value,
    };
    final totalPanels = boards.boards.fold<int>(
      0,
      (sum, board) => sum + board.panels.length,
    );

    final messenger = ScaffoldMessenger.maybeOf(widget.messengerContext);
    final appVersion = await UpdateService.getAppVersion();
    final report = formatResourceUsageReport(
      snapshot: _snap,
      scope: scope,
      registeredSessions: registeredSessions,
      agentSessions: agentSessions,
      appVersion: appVersion,
      boards: ResourceBoardSummary(
        boardCount: boards.boards.length,
        totalPanels: totalPanels,
        activeBoardPanels: activeBoard?.panels.length ?? 0,
        activeBoardName: activeBoard?.name,
        panelTypeCounts: labeledTypes,
      ),
    );
    await copyToClipboard(report);
    messenger?.showSnackBar(
      const SnackBar(
        content: Text('Resource report copied to clipboard'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final onSurface = Theme.of(context).colorScheme.onSurface;
    final mutedColor = context.appColors.textMuted;
    final host = _snap.host;
    final ramSharePercent = resourceRamSharePercent(_snap);
    // CPU sums every process (100% = 1 core); show the share of the whole
    // machine so 814% reads as "half the Mac", not "8x overloaded".
    final coreCount = host.cpuCoreCount;
    final cpuHint = coreCount > 0
        ? '≈${(_snap.totalCpuPercent / (coreCount * 100) * 100).clamp(0.0, 100.0).toStringAsFixed(0)}% of $coreCount cores'
        : null;
    final memBarColor = resourceMemoryBarColor(colors, host.usedPercent);

    // Separate registered sessions from agent-scanned ones.
    final monitorService = ResourceMonitorService.instance;
    final registeredPids = monitorService.registeredPids;
    final boards = widget.boardCubit.state.boards;
    final scope = monitorService.scope;
    final registeredSessions = _snap.sessions
        .where((s) => registeredPids.contains(s.pid))
        .map((s) => enrichResourceSessionFromBoards(s, boards))
        .where((s) => shouldShowYoloitResourceSession(s, scope))
        .toList();
    final agentSessions = _snap.sessions
        .where((s) => !registeredPids.contains(s.pid))
        .toList();

    return Stack(
      children: [
        // Tap-outside to close
        Positioned.fill(
          child: GestureDetector(
            onTap: widget.onClose,
            behavior: HitTestBehavior.translucent,
          ),
        ),
        Positioned(
          left: widget.position.dx,
          top: widget.position.dy,
          width: 300,
          child: Material(
            color: Colors.transparent,
            child: Container(
              decoration: BoxDecoration(
                color: colors.surfaceElevated,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: colors.border),
                boxShadow: [
                  BoxShadow(
                    color: colors.textPrimary.withAlpha(120),
                    blurRadius: 16,
                  ),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Header
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 12, 10, 8),
                    child: Row(
                      children: [
                        Icon(
                          Icons.monitor_heart_outlined,
                          size: 13,
                          color: colors.primary,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            'RESOURCE USAGE',
                            style: TextStyle(
                              color: onSurface,
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 1,
                            ),
                          ),
                        ),
                        GestureDetector(
                          onTap: () =>
                              ResourceMonitorService.instance.pollNow(),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            child: Icon(
                              Icons.refresh,
                              size: 13,
                              color: mutedColor,
                            ),
                          ),
                        ),
                        Tooltip(
                          message: 'Copy diagnostic report',
                          child: GestureDetector(
                            onTap: () => unawaited(_copyDiagnosticReport()),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                              ),
                              child: Icon(
                                Icons.content_copy_outlined,
                                size: 13,
                                color: mutedColor,
                              ),
                            ),
                          ),
                        ),
                        GestureDetector(
                          onTap: widget.onClose,
                          child: Icon(Icons.close, size: 12, color: mutedColor),
                        ),
                      ],
                    ),
                  ),
                  Divider(height: 1, color: colors.border),

                  // Scrollable content — the process list easily outgrows
                  // the screen, so it must scroll instead of overflowing.
                  Flexible(
                    child: SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(14, 8, 14, 0),
                            child: ValueListenableBuilder<ResourceMonitorScope>(
                              valueListenable:
                                  ResourceMonitorService.instance.scopeNotifier,
                              builder: (context, scope, _) {
                                return SegmentedButton<ResourceMonitorScope>(
                                  segments: ResourceMonitorScope.values
                                      .map(
                                        (value) => ButtonSegment(
                                          value: value,
                                          label: Text(
                                            value.label,
                                            style: const TextStyle(
                                              fontSize: 10,
                                            ),
                                          ),
                                        ),
                                      )
                                      .toList(),
                                  selected: {scope},
                                  onSelectionChanged: (selection) {
                                    if (selection.isEmpty) return;
                                    unawaited(
                                      ResourceMonitorService.instance.setScope(
                                        selection.first,
                                      ),
                                    );
                                  },
                                  style: ButtonStyle(
                                    visualDensity: VisualDensity.compact,
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                    padding: WidgetStatePropertyAll(
                                      EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 4,
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),
                          const SizedBox(height: 8),

                          // 3-column metric grid: CPU total%, Memory total, RAM share%
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 10,
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Tooltip(
                                    message:
                                        'Sum over the app and every process it '
                                        'spawned (terminals, runs, agents). '
                                        '100% = one CPU core, the same unit '
                                        'Activity Monitor uses per process.',
                                    child: _StatCell(
                                      label: 'CPU',
                                      value:
                                          '${_snap.totalCpuPercent.toStringAsFixed(1)}%',
                                      hint: cpuHint,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: _StatCell(
                                    label: 'MEMORY',
                                    value: formatBytes(_snap.totalMemoryBytes),
                                  ),
                                ),
                                Expanded(
                                  child: _StatCell(
                                    label: 'RAM SHARE',
                                    value:
                                        '${ramSharePercent.toStringAsFixed(1)}%',
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Divider(height: 1, color: colors.border),

                          // HOST section
                          Padding(
                            padding: const EdgeInsets.fromLTRB(14, 10, 14, 0),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Tooltip(
                                  message:
                                      'Total RAM of your Mac (all processes combined)',
                                  child: Text(
                                    'SYSTEM RAM',
                                    style: TextStyle(
                                      color: mutedColor,
                                      fontSize: 9,
                                      letterSpacing: 0.8,
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 5),
                                Row(
                                  children: [
                                    Text(
                                      '${formatBytes(host.usedBytes)} used / ${formatBytes(host.totalBytes)} total',
                                      style: TextStyle(
                                        color: onSurface,
                                        fontSize: 10,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 5),
                                // Progress bar
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(2),
                                  child: SizedBox(
                                    height: 4,
                                    child: LinearProgressIndicator(
                                      value: (host.usedPercent / 100).clamp(
                                        0.0,
                                        1.0,
                                      ),
                                      backgroundColor: colors.surfaceElevated,
                                      valueColor: AlwaysStoppedAnimation<Color>(
                                        memBarColor,
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 8),
                                // Load avg row
                                Row(
                                  children: [
                                    Text(
                                      'LOAD AVG',
                                      style: TextStyle(
                                        color: mutedColor,
                                        fontSize: 9,
                                        letterSpacing: 0.8,
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Text(
                                      host.loadAverage1m.toStringAsFixed(2),
                                      style: TextStyle(
                                        color: onSurface,
                                        fontSize: 10,
                                        fontFamily: 'monospace',
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 10),
                              ],
                            ),
                          ),

                          BlocBuilder<BoardCubit, BoardState>(
                            builder: (context, boardState) {
                              final activeBoard = boardState.activeBoard;
                              if (!boardState.isLoaded && activeBoard == null) {
                                return const SizedBox.shrink();
                              }
                              return _BoardResourceSection(
                                boards: boardState.boards,
                                activeBoard: activeBoard,
                              );
                            },
                          ),

                          // SESSIONS section (registered PTYs + yoloitd board terminals)
                          if (registeredSessions.isNotEmpty) ...[
                            Divider(height: 1, color: colors.border),
                            Padding(
                              padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
                              child: Text(
                                ResourceMonitorService.instance.scope ==
                                        ResourceMonitorScope.yoloitOnly
                                    ? 'YOLOIT PROCESSES'
                                    : 'SESSIONS',
                                style: TextStyle(
                                  color: mutedColor,
                                  fontSize: 9,
                                  letterSpacing: 0.8,
                                ),
                              ),
                            ),
                            ...registeredSessions.map(
                              (s) => _SessionRow(
                                session: s,
                                boardCubit: widget.boardCubit,
                                onClose: widget.onClose,
                              ),
                            ),
                          ],

                          // AGENTS section (ps-scanned unregistered agents)
                          if (agentSessions.isNotEmpty) ...[
                            Divider(height: 1, color: colors.border),
                            Padding(
                              padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
                              child: Text(
                                'AGENTS & TOOLS',
                                style: TextStyle(
                                  color: mutedColor,
                                  fontSize: 9,
                                  letterSpacing: 0.8,
                                ),
                              ),
                            ),
                            ...agentSessions.map(
                              (s) => _SessionRow(
                                session: s,
                                boardCubit: widget.boardCubit,
                                onClose: widget.onClose,
                              ),
                            ),
                          ],

                          const SizedBox(height: 8),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _StatCell extends StatelessWidget {
  const _StatCell({required this.label, required this.value, this.hint});
  final String label;
  final String value;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    final onSurface = Theme.of(context).colorScheme.onSurface;
    final mutedColor = context.appColors.textMuted;
    // NOTE: this cell must stay free of ParentDataWidgets (no Expanded) —
    // callers wrap it in Expanded, and one call site nests it inside a
    // Tooltip, whose MouseRegion ancestor breaks Flex ParentData if the
    // Expanded lives here.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: TextStyle(color: mutedColor, fontSize: 9, letterSpacing: 0.6),
        ),
        const SizedBox(height: 2),
        Text(
          value,
          style: TextStyle(
            color: onSurface,
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
        if (hint != null) ...[
          const SizedBox(height: 2),
          Text(
            hint!,
            style: TextStyle(color: mutedColor, fontSize: 8),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ],
    );
  }
}

class _BoardResourceSection extends StatelessWidget {
  const _BoardResourceSection({
    required this.boards,
    required this.activeBoard,
  });

  final List<BoardDocument> boards;
  final BoardDocument? activeBoard;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final onSurface = Theme.of(context).colorScheme.onSurface;
    final mutedColor = context.appColors.textMuted;
    final totalPanels = boards.fold<int>(
      0,
      (sum, board) => sum + board.panels.length,
    );
    final activePanels = activeBoard?.panels.length ?? 0;
    final typeCounts = resourcePanelTypeCounts(activeBoard?.panels ?? const []);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Divider(height: 1, color: colors.border),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
          child: Text(
            'BOARDS & PANELS',
            style: TextStyle(
              color: mutedColor,
              fontSize: 9,
              letterSpacing: 0.8,
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 2, 14, 2),
          child: Row(
            children: [
              Icon(Icons.dashboard_outlined, size: 11, color: colors.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  activeBoard?.name ?? 'No active board',
                  style: TextStyle(color: onSurface, fontSize: 11),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '$activePanels / $totalPanels panels',
                style: TextStyle(
                  color: mutedColor,
                  fontSize: 10,
                  fontFamily: 'monospace',
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 2, 14, 6),
          child: Row(
            children: [
              Icon(Icons.view_carousel_outlined, size: 11, color: mutedColor),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${boards.length} boards',
                  style: TextStyle(color: mutedColor, fontSize: 10),
                ),
              ),
            ],
          ),
        ),
        if (typeCounts.isNotEmpty)
          ...typeCounts.entries
              .take(5)
              .map(
                (entry) => _PanelTypeRow(type: entry.key, count: entry.value),
              ),
        if (typeCounts.length > 5)
          Padding(
            padding: const EdgeInsets.fromLTRB(33, 2, 14, 6),
            child: Text(
              '+${typeCounts.length - 5} more types',
              style: TextStyle(color: mutedColor, fontSize: 10),
            ),
          ),
      ],
    );
  }
}

class _PanelTypeRow extends StatelessWidget {
  const _PanelTypeRow({required this.type, required this.count});

  final String type;
  final int count;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final mutedColor = context.appColors.textMuted;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 2, 14, 2),
      child: Row(
        children: [
          Icon(Icons.circle, size: 5, color: colors.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              resourcePanelTypeLabel(type),
              style: TextStyle(color: mutedColor, fontSize: 10),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Text(
            '$count',
            style: TextStyle(
              color: mutedColor,
              fontSize: 10,
              fontFamily: 'monospace',
            ),
          ),
        ],
      ),
    );
  }
}

/// Percentage of total host RAM consumed by the app and its sessions.
@visibleForTesting
double resourceRamSharePercent(ResourceSnapshot snap) {
  final totalBytes = snap.host.totalBytes;
  if (totalBytes <= 0) return 0.0;
  return (snap.totalMemoryBytes / totalBytes * 100).clamp(0.0, 100.0);
}

/// Host RAM progress bar color: error ≥90%, warning ≥70%, primary otherwise.
@visibleForTesting
Color resourceMemoryBarColor(AppColorScheme colors, double usedPercent) {
  if (usedPercent >= 90) return colors.statusError;
  if (usedPercent >= 70) return colors.statusWarning;
  return colors.primary;
}

@visibleForTesting
Map<String, int> resourcePanelTypeCounts(List<BoardPanelInstance> panels) {
  final counts = <String, int>{};
  for (final panel in panels) {
    counts.update(panel.type, (count) => count + 1, ifAbsent: () => 1);
  }
  final entries = counts.entries.toList()
    ..sort((a, b) {
      final byCount = b.value.compareTo(a.value);
      if (byCount != 0) return byCount;
      return resourcePanelTypeLabel(
        a.key,
      ).compareTo(resourcePanelTypeLabel(b.key));
    });
  return Map.fromEntries(entries);
}

@visibleForTesting
String resourcePanelTypeLabel(String type) {
  final plugin = BoardPluginRegistry.instance.pluginFor(type);
  if (plugin != null) return plugin.displayName;
  return type
      .replaceFirst(RegExp(r'^board\.'), '')
      .replaceAll('.', ' ')
      .replaceAll('_', ' ');
}

@visibleForTesting
SessionStat enrichResourceSessionFromBoards(
  SessionStat session,
  List<BoardDocument> boards,
) {
  if (_hasPanelId(session.metadata)) {
    return session;
  }
  final sessionKey = session.sessionKey ?? _sessionKeyFromLabel(session.label);
  if (sessionKey == null || sessionKey.isEmpty) {
    return session;
  }
  final persisted = ResourceMonitorService.instance.metadataForRuntimeSession(
    sessionKey,
  );
  if (_hasPanelId(persisted)) {
    return session.copyWith(metadata: persisted);
  }
  final metadata = _terminalMetadataForBoards(boards, sessionKey);
  if (metadata == null) {
    return session;
  }
  return session.copyWith(metadata: metadata);
}

bool _hasPanelId(ResourceSessionMetadata? metadata) {
  return metadata?.panelId?.isNotEmpty ?? false;
}

ResourceSessionMetadata? _terminalMetadataForBoards(
  List<BoardDocument> boards,
  String sessionKey,
) {
  for (final board in boards) {
    for (final panel in board.panels) {
      final metadata = _terminalPanelMetadata(board, panel, sessionKey);
      if (metadata != null) return metadata;
    }
  }
  return null;
}

ResourceSessionMetadata? _terminalPanelMetadata(
  BoardDocument board,
  BoardPanelInstance panel,
  String sessionKey,
) {
  if (panel.type != 'board.terminal') return null;
  final rawConfig = panel.state['config'];
  if (rawConfig is! Map) return null;
  final config = BoardTerminalConfig.fromJson(
    Map<String, dynamic>.from(rawConfig),
  );
  if (config.sessionId != sessionKey) return null;
  final sessionName = config.sessionName.trim();
  final panelTitle = panel.title.trim().isEmpty
      ? (sessionName.isEmpty ? 'Terminal' : sessionName)
      : panel.title.trim();
  return ResourceSessionMetadata(
    kind: 'terminal',
    boardId: board.id,
    boardName: board.name,
    panelId: panel.id,
    panelTitle: panelTitle,
    panelType: panel.type,
    workspacePath: config.workingDir.trim(),
    provider: 'terminal',
  );
}

@visibleForTesting
bool shouldShowYoloitResourceSession(
  SessionStat session,
  ResourceMonitorScope scope,
) {
  if (scope != ResourceMonitorScope.yoloitOnly) return true;
  final panelId = session.metadata?.panelId;
  return panelId != null && panelId.isNotEmpty;
}

String? _sessionKeyFromLabel(String label) {
  final trimmed = label.trim();
  if (trimmed.startsWith('board_terminal_')) return trimmed;
  return null;
}

class _SessionRow extends StatelessWidget {
  const _SessionRow({
    required this.session,
    required this.boardCubit,
    this.onClose,
  });

  final SessionStat session;
  final BoardCubit boardCubit;
  final VoidCallback? onClose;

  Future<void> _open(BuildContext context) async {
    await openResourceSessionPanel(
      context: context,
      boardCubit: boardCubit,
      session: session,
      onClose: onClose,
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final onSurface = Theme.of(context).colorScheme.onSurface;
    final mutedColor = context.appColors.textMuted;
    final metadata = session.metadata;
    final label = _sessionDisplayLabel(session);
    final canFocus = metadata?.panelId?.isNotEmpty ?? false;
    final details = _sessionDetails(session);
    return Tooltip(
      message: canFocus
          ? 'Open on board\n$details'
          : 'Terminal panel not linked',
      waitDuration: const Duration(milliseconds: 350),
      child: InkWell(
        onTap: () => _open(context),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 3, 14, 3),
          child: Row(
            children: [
              Icon(
                canFocus ? Icons.center_focus_strong_outlined : Icons.circle,
                size: canFocus ? 9 : 5,
                color: colors.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      style: TextStyle(color: onSurface, fontSize: 11),
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (metadata != null)
                      Text(
                        [
                          if (metadata.boardName?.trim().isNotEmpty ?? false)
                            metadata.boardName!.trim(),
                          if (metadata.workspacePath?.trim().isNotEmpty ??
                              false)
                            metadata.workspacePath!.trim(),
                          'pid ${session.pid}',
                        ].where((part) => part.isNotEmpty).join(' · '),
                        style: TextStyle(color: mutedColor, fontSize: 8.5),
                        overflow: TextOverflow.ellipsis,
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '${session.cpuPercent.toStringAsFixed(1)}%',
                style: TextStyle(
                  color: mutedColor,
                  fontSize: 10,
                  fontFamily: 'monospace',
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 56,
                child: Text(
                  formatBytes(session.memoryBytes),
                  style: TextStyle(
                    color: mutedColor,
                    fontSize: 10,
                    fontFamily: 'monospace',
                  ),
                  textAlign: TextAlign.right,
                ),
              ),
              if (resourceSessionCanStop(session)) ...[
                const SizedBox(width: 4),
                _StopResourceSessionButton(session: session),
              ],
            ],
          ),
        ),
      ),
    );
  }

  static String _sessionDisplayLabel(SessionStat session) {
    final metadata = session.metadata;
    return metadata?.displayLabel ?? formatSessionLabel(session.label);
  }

  static String _sessionDetails(SessionStat session) {
    final metadata = session.metadata;
    return [
      if (metadata?.boardName?.trim().isNotEmpty ?? false)
        metadata!.boardName!.trim(),
      if (metadata?.workspacePath?.trim().isNotEmpty ?? false)
        metadata!.workspacePath!.trim(),
      'pid ${session.pid}',
    ].join(' · ');
  }
}

/// it in isolation (without the full resource monitor polling loop).
@visibleForTesting
class SessionRowTestWrapper extends StatelessWidget {
  const SessionRowTestWrapper({
    super.key,
    required this.session,
    required this.boardCubit,
    this.onClose,
  });

  final SessionStat session;
  final BoardCubit boardCubit;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    return _SessionRow(
      session: session,
      boardCubit: boardCubit,
      onClose: onClose,
    );
  }
}

/// Opens the board terminal panel linked to a resource session, switching
/// boards first when needed. Falls back to a snackbar when the session is
/// not linked to any board panel.
@visibleForTesting
Future<void> openResourceSessionPanel({
  required BuildContext context,
  required BoardCubit boardCubit,
  required SessionStat session,
  VoidCallback? onClose,
}) async {
  onClose?.call();
  final resolved = enrichResourceSessionFromBoards(
    session,
    boardCubit.state.boards,
  );
  final panelId = resolved.metadata?.panelId;
  final boardId = resolved.metadata?.boardId;
  if (panelId != null && panelId.isNotEmpty) {
    if (boardId != null &&
        boardId.isNotEmpty &&
        boardCubit.state.activeBoardId != boardId) {
      await boardCubit.setActiveBoard(boardId);
    }
    await boardCubit.focusPanel(panelId, boardId: boardId, zoomOnFocus: true);
    return;
  }
  final messenger = ScaffoldMessenger.maybeOf(context);
  messenger?.showSnackBar(
    const SnackBar(
      content: Text('Could not find a board terminal panel for this process'),
    ),
  );
}

class _StopResourceSessionButton extends StatelessWidget {
  const _StopResourceSessionButton({required this.session});

  final SessionStat session;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: 'Stop session',
      waitDuration: const Duration(milliseconds: 350),
      child: IconButton(
        visualDensity: VisualDensity.compact,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints.tightFor(width: 24, height: 24),
        iconSize: 14,
        color: Theme.of(context).colorScheme.error,
        onPressed: () => confirmStopResourceSession(context, session),
        icon: const Icon(Icons.stop_circle_outlined),
      ),
    );
  }
}

/// Confirmation dialog → kill flow for stopping a resource session.
@visibleForTesting
Future<void> confirmStopResourceSession(
  BuildContext context,
  SessionStat session,
) async {
  final label =
      session.metadata?.displayLabel ?? formatSessionLabel(session.label);
  final shouldStop = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('Stop session?'),
      content: Text('Stop $label (pid ${session.pid})?'),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton.icon(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          icon: const Icon(Icons.stop_circle_outlined),
          label: const Text('Stop'),
        ),
      ],
    ),
  );
  if (shouldStop != true || !context.mounted) return;
  final stopped = ResourceMonitorService.instance.stopProcess(session.pid);
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(
        stopped
            ? 'Stopped $label'
            : 'Could not stop $label. It may have already exited.',
      ),
    ),
  );
}

@visibleForTesting
bool resourceSessionCanStop(SessionStat session) {
  final metadata = session.metadata;
  if (metadata != null) {
    final kind = metadata.kind.toLowerCase();
    if (kind == 'terminal') return false;
    if (kind == 'ai chat') return true;
  }
  final label = session.label.toLowerCase();
  return const [
    'copilot',
    'claude',
    'cursor',
    'cursor-agent',
    'codex',
    'opencode',
    'kimi',
    'gemini',
    'node',
    'python',
  ].any(label.contains);
}

class _RuntimeRestartBanner extends StatelessWidget {
  const _RuntimeRestartBanner({required this.onRestart});

  final VoidCallback onRestart;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return Container(
      color: colors.accentOrange.withAlpha(30),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Row(
        children: [
          Icon(Icons.update, size: 16, color: colors.accentOrange),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Terminal runtime updated. Active sessions will need to be restarted.',
              style: TextStyle(fontSize: 12, color: colors.accentOrange),
            ),
          ),
          TextButton(
            onPressed: onRestart,
            child: Text(
              'Restart Runtime',
              style: TextStyle(color: colors.accentOrange),
            ),
          ),
        ],
      ),
    );
  }
}
