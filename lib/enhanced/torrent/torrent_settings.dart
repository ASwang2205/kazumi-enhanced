part of 'torrent.dart';

class _SettingsDialog extends StatefulWidget {
  const _SettingsDialog({required this.current});
  final TorrentSettings current;
  @override
  State<_SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<_SettingsDialog> {
  final _form = GlobalKey<FormState>();
  late bool _enabled = widget.current.enabled;
  late bool _metered = widget.current.allowMetered;
  late bool _upload = widget.current.upload;
  late bool _seed = widget.current.seeding;
  late bool _prefetch = widget.current.prefetch;
  late int _up = widget.current.uploadKiB;
  late int _down = widget.current.downloadKiB;
  late int _active = widget.current.maxActive;
  late int _daily = widget.current.dailyMiB;

  Widget _number(
    String label,
    int value,
    int min,
    int max,
    ValueChanged<int> save,
  ) => TextFormField(
    initialValue: '$value',
    keyboardType: TextInputType.number,
    decoration: InputDecoration(labelText: label),
    validator: (text) {
      final number = int.tryParse(text ?? '');
      return number == null || number < min || number > max
          ? '请输入 $min – $max'
          : null;
    },
    onSaved: (text) => save(int.parse(text!)),
  );

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('BT 传输设置'),
    content: SizedBox(
      width: 500,
      child: SingleChildScrollView(
        child: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SwitchListTile(
                title: const Text('启用 BT'),
                subtitle: const Text('关闭后仍可播放已校验的本地下载'),
                value: _enabled,
                onChanged: (value) => setState(() => _enabled = value),
              ),
              SwitchListTile(
                title: const Text('允许计费网络'),
                subtitle: const Text('包括移动数据和按流量计费的 Wi‑Fi'),
                value: _metered,
                onChanged: (value) => setState(() => _metered = value),
              ),
              SwitchListTile(
                title: const Text('下载期间上传'),
                value: _upload,
                onChanged: (value) => setState(() => _upload = value),
              ),
              SwitchListTile(
                title: const Text('完成后做种'),
                value: _seed,
                onChanged: (value) => setState(() => _seed = value),
              ),
              SwitchListTile(
                title: const Text('播放时预读'),
                subtitle: const Text('仅预读当前已选择文件；不会启动下一集任务'),
                value: _prefetch,
                onChanged: (value) => setState(() => _prefetch = value),
              ),
              _number('上传上限（KiB/s）', _up, 1, 102400, (value) => _up = value),
              _number(
                '下载上限（KiB/s）',
                _down,
                16,
                102400,
                (value) => _down = value,
              ),
              _number('最多同时进行的任务数', _active, 1, 8, (value) => _active = value),
              _number(
                '每日数据上限（MiB；0 表示不限额）',
                _daily,
                0,
                1048576,
                (value) => _daily = value,
              ),
              const Padding(
                padding: EdgeInsets.only(top: 12),
                child: Text('用量统计为 BT 有效负载近似值，不包含协议开销。系统可限制后台传输时长。'),
              ),
            ],
          ),
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: () {
          if (!_form.currentState!.validate()) return;
          _form.currentState!.save();
          Navigator.pop(
            context,
            TorrentSettings(
              enabled: _enabled,
              allowMetered: _metered,
              upload: _upload,
              seeding: _seed,
              prefetch: _prefetch,
              uploadKiB: _up,
              downloadKiB: _down,
              maxActive: _active,
              dailyMiB: _daily,
            ),
          );
        },
        child: const Text('保存设置'),
      ),
    ],
  );
}
