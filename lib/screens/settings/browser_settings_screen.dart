import 'package:flutter/material.dart';

import '../../models/browser_settings.dart';
import '../../services/thumbnail_service.dart';

class BrowserSettingsScreen extends StatefulWidget {
  const BrowserSettingsScreen({super.key});

  @override
  State<BrowserSettingsScreen> createState() => _BrowserSettingsScreenState();
}

class _BrowserSettingsScreenState extends State<BrowserSettingsScreen> {
  BrowserSettings _settings = const BrowserSettings();
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final loaded = await BrowserSettings.load();
    if (mounted) {
      setState(() {
        _settings = loaded;
        _loading = false;
      });
    }
  }

  Future<void> _update(BrowserSettings next) async {
    setState(() => _settings = next);
    await next.save();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('列表与界面设置')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Card(
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '列表缩略图宽度：${_settings.listThumbWidth.round()} px（高 ${_settings.listThumbHeight.round()} px）',
                            ),
                            Slider(
                              value: _settings.listThumbWidth,
                              min: 80,
                              max: 150,
                              divisions: 14,
                              label: '${_settings.listThumbWidth.round()} px',
                              onChanged: (v) => _update(
                                _settings.copyWith(listThumbWidth: v),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const Divider(height: 1),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '列表行上下间距（到分割线）：${_settings.listVerticalPadding.round()} px',
                            ),
                            Slider(
                              value: _settings.listVerticalPadding,
                              min: 0,
                              max: 16,
                              divisions: 16,
                              label: '${_settings.listVerticalPadding.round()} px',
                              onChanged: (v) => _update(
                                _settings.copyWith(listVerticalPadding: v),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
    );
  }
}

