import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../playback_preferences.dart';
import '../ui/device_form.dart';
import '../ui/tv/tv_focus.dart';
import '../ui/user_mode.dart';

typedef PlaybackChoice = ({PlaybackPreferences options, bool external});

String _simpleName(PlaybackKernel kernel) => switch (kernel) {
  PlaybackKernel.auto => '自动选择（推荐）',
  PlaybackKernel.mpv => '兼容播放器',
  PlaybackKernel.system || PlaybackKernel.avplayer => '设备自带播放器',
  PlaybackKernel.media3 => '内置播放器',
  PlaybackKernel.browser => '浏览器播放器',
};

String _decoderName(PlaybackDecoder decoder) => switch (decoder) {
  PlaybackDecoder.auto => '自动',
  PlaybackDecoder.hardware => '硬件解码',
  PlaybackDecoder.software => '软件解码',
};

String _rendererName(PlaybackRenderer renderer) => switch (renderer) {
  PlaybackRenderer.auto => '自动',
  PlaybackRenderer.surface => 'SurfaceView',
  PlaybackRenderer.texture => 'TextureView',
  PlaybackRenderer.gpu => 'GPU 渲染',
  PlaybackRenderer.embed => 'MediaCodec 直出',
};

String get _externalName => kIsWeb ? '浏览器新标签页' : '第三方播放器';

String _selectedKernel(PlaybackPreferences options, {bool simple = false}) {
  if (options.supportsExternal && options.externalByDefault) return simple && !kIsWeb ? '用其他应用播放' : _externalName;
  if (simple) return _simpleName(options.availableKernels.contains(options.kernel) ? options.kernel : PlaybackKernel.auto);
  if (options.kernel == PlaybackKernel.auto || !options.availableKernels.contains(options.kernel)) return '推荐 · ${options.resolvedKernel.label}';
  return options.kernel.label;
}

/// The settings page saves the returned preferences. A detail or player page uses the choice for its current session.
Future<PlaybackChoice?> showPlaybackOptions(BuildContext context, {required PlaybackPreferences initial, bool allowExternal = true, bool global = false}) {
  final mode = AppScope.read(context).userMode.mode;
  final tv = isTv(context);
  return showDialog<PlaybackChoice>(
    context: context,
    builder: (_) => _PlaybackOptions(initial: initial, mode: mode, tv: tv, global: global, allowExternal: allowExternal && initial.supportsExternal),
  );
}

class PlaybackSettings extends StatefulWidget {
  const PlaybackSettings({super.key});

  @override
  State<PlaybackSettings> createState() => _PlaybackSettingsState();
}

class _PlaybackSettingsState extends State<PlaybackSettings> {
  Future<void> _choose() async {
    final store = AppScope.read(context).settings;
    final choice = await showPlaybackOptions(context, initial: PlaybackPreferences.load(store), global: true);
    if (choice == null) return;
    await choice.options.save(store);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final state = AppScope.of(context);
    final options = PlaybackPreferences.load(state.settings);
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Card(
        child: ListTile(
          key: const Key('playback-defaults'),
          leading: const Icon(Icons.movie_outlined),
          title: const Text('默认播放器'),
          subtitle: Text(_selectedKernel(options, simple: state.userMode.simple)),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: _choose,
        ),
      ),
    );
  }
}

class _PlaybackOptions extends StatefulWidget {
  const _PlaybackOptions({required this.initial, required this.mode, required this.tv, required this.global, required this.allowExternal});

  final PlaybackPreferences initial;
  final UserMode mode;
  final bool tv;
  final bool global;
  final bool allowExternal;

  @override
  State<_PlaybackOptions> createState() => _PlaybackOptionsState();
}

class _PlaybackOptionsState extends State<_PlaybackOptions> {
  late PlaybackPreferences _options = widget.initial.copyWith(externalByDefault: widget.global && widget.allowExternal && widget.initial.externalByDefault);
  late final _parameters = TextEditingController(text: widget.initial.mpvOptions);
  bool get _advanced => !_options.externalByDefault && widget.mode == UserMode.developer && _options.resolvedKernel == PlaybackKernel.mpv;
  String? get _error => _advanced ? PlaybackPreferences.validateMpvOptions(_parameters.text) : null;

  @override
  void dispose() {
    _parameters.dispose();
    super.dispose();
  }

  void _selectKernel(PlaybackKernel kernel) {
    if (widget.mode == UserMode.simple) {
      final next = _options.copyWith(kernel: kernel, decoder: PlaybackDecoder.auto, renderer: PlaybackRenderer.auto, externalByDefault: false);
      Navigator.pop<PlaybackChoice>(context, (options: next, external: false));
      return;
    }
    var next = _options.copyWith(kernel: kernel, externalByDefault: false);
    if (!next.availableDecoders.contains(next.decoder)) next = next.copyWith(decoder: PlaybackDecoder.auto);
    if (!next.availableRenderers.contains(next.renderer)) next = next.copyWith(renderer: PlaybackRenderer.auto);
    setState(() => _options = next);
  }

  Widget _choices<T extends Enum>(String title, List<T> values, T? selected, String Function(T) label, ValueChanged<T> onChanged, {bool autofocus = false}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              for (final value in values)
                ChoiceChip(
                  key: ValueKey('$title-${value.name}'),
                  autofocus: autofocus && value == selected,
                  label: Text(label(value)),
                  selected: value == selected,
                  onSelected: (_) => onChanged(value),
                ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final simple = widget.mode == UserMode.simple;
    final recommended = _options.copyWith(kernel: PlaybackKernel.auto, externalByDefault: false);
    final kernels = _options.availableKernels;
    final selected = _options.externalByDefault ? null : (kernels.contains(_options.kernel) ? _options.kernel : PlaybackKernel.auto);
    final simpleSelected = selected == recommended.resolvedKernel ? PlaybackKernel.auto : selected;
    String kernelLabel(PlaybackKernel kernel) => kernel == PlaybackKernel.auto ? _selectedKernel(recommended) : kernel.label;
    final dialog = AlertDialog(
      key: const Key('playback-options'),
      title: Text(widget.global ? '默认播放器' : '本次播放'),
      scrollable: true,
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (simple)
              for (final kernel in kernels.where((kernel) => kernel != recommended.resolvedKernel))
                ListTile(
                  key: ValueKey('播放器-${kernel.name}'),
                  contentPadding: EdgeInsets.zero,
                  autofocus: widget.tv && kernel == simpleSelected,
                  title: Text(_simpleName(kernel)),
                  trailing: kernel == simpleSelected ? const Icon(Icons.check_rounded) : null,
                  onTap: () => _selectKernel(kernel),
                )
            else ...[
              _choices('播放器', kernels, selected, kernelLabel, _selectKernel, autofocus: widget.tv),
              if (!_options.externalByDefault && _options.availableDecoders.length > 1)
                _choices('解码方式', _options.availableDecoders, _options.effectiveDecoder, _decoderName, (decoder) {
                  var next = _options.copyWith(decoder: decoder);
                  if (!next.availableRenderers.contains(next.renderer)) next = next.copyWith(renderer: PlaybackRenderer.auto);
                  setState(() => _options = next);
                }),
              if (!_options.externalByDefault && _options.availableRenderers.length > 1)
                _choices(
                  '视频输出',
                  _options.availableRenderers,
                  _options.effectiveRenderer,
                  _rendererName,
                  (renderer) => setState(() => _options = _options.copyWith(renderer: renderer)),
                ),
              if (_advanced) ...[
                TextField(
                  key: const Key('playback-mpv-options'),
                  controller: _parameters,
                  minLines: 2,
                  maxLines: 5,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    labelText: 'mpv 高级参数',
                    hintText: 'deinterlace=auto',
                    helperText: '每行填写一项，例如 scale=bilinear',
                    errorText: _error,
                    errorMaxLines: 3,
                    border: const OutlineInputBorder(),
                  ),
                  onChanged: (_) => setState(() {}),
                ),
                ExpansionTile(
                  key: const Key('mpv-supported-options'),
                  tilePadding: EdgeInsets.zero,
                  title: const Text('可用参数'),
                  children: [Align(alignment: Alignment.centerLeft, child: SelectableText(PlaybackPreferences.mpvOptionNames.join('、')))],
                ),
              ],
            ],
            if (widget.allowExternal)
              ListTile(
                key: const Key('playback-external'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.open_in_new_rounded),
                autofocus: widget.tv && _options.externalByDefault,
                title: Text(simple && !kIsWeb ? '用其他应用播放' : (widget.global ? _externalName : (kIsWeb ? '在新标签页播放' : '用第三方播放器打开'))),
                trailing: _options.externalByDefault ? const Icon(Icons.check_rounded) : null,
                onTap: () {
                  if (!widget.global) {
                    Navigator.pop<PlaybackChoice>(context, (options: widget.initial, external: true));
                  } else if (simple) {
                    Navigator.pop<PlaybackChoice>(context, (options: _options.copyWith(externalByDefault: true), external: false));
                  } else {
                    setState(() => _options = _options.copyWith(externalByDefault: true));
                  }
                },
              ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        if (!simple)
          FilledButton(
            key: const Key('playback-apply'),
            onPressed: _error != null
                ? null
                : () => Navigator.pop<PlaybackChoice>(context, (
                    options: _advanced ? _options.copyWith(mpvOptions: _parameters.text.trim()) : _options,
                    external: false,
                  )),
            child: Text(widget.global ? '保存' : '应用'),
          ),
      ],
    );
    if (!widget.tv) return dialog;
    return CallbackShortcuts(
      bindings: {
        for (final key in [LogicalKeyboardKey.goBack, LogicalKeyboardKey.browserBack, LogicalKeyboardKey.gameButtonB])
          SingleActivator(key): () => Navigator.pop(context),
      },
      child: FocusTraversalGroup(policy: TvTraversalPolicy(), child: dialog),
    );
  }
}
