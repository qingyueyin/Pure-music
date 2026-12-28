import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:pure_music/core/design_tokens.dart';
import 'package:pure_music/core/log/issue_report.dart';
import 'package:pure_music/core/log/issue_timeline.dart';
import 'package:pure_music/core/utils.dart';
import 'package:pure_music/services/native/library_index_service.dart';

const appDataDirError = '无法写入应用数据目录，请检查磁盘空间和文件夹权限后重启应用';

class CopyIndexLogButton extends StatelessWidget {
  const CopyIndexLogButton({super.key});

  Future<void> _copyLog() async {
    try {
      final text = fitIssueLogToBudget(LogMemory.instance.records, 60 * 1024);
      await Clipboard.setData(ClipboardData(text: text));
      showTextOnSnackBar('已复制本次运行的日志', variant: ToastVariant.success);
    } catch (_) {
      showTextOnSnackBar('复制日志失败，请重试', variant: ToastVariant.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!enableIssueReporting) return const SizedBox.shrink();
    return TextButton.icon(
      onPressed: _copyLog,
      icon: const Icon(Symbols.content_copy, size: 16),
      label: const Text('复制日志'),
    );
  }
}

/// 曲库扫描进度视图：阶段文案 + 进度条 + 完成后的不可读文件计数。
/// 供启动扫描页、首次建库视图和手动刷新对话框共用；重试由调用者提供回调。
class IndexProgressView extends StatelessWidget {
  const IndexProgressView({
    super.key,
    this.state,
    this.errorMessage,
    this.onRetry,
  });

  /// 最新一次进度状态；流尚未吐出首条或出错后为 null。
  final LibraryIndexState? state;

  /// 失败信息；非空时展示失败态。
  final String? errorMessage;

  /// 失败态的重试回调；为 null 则不显示重试按钮。
  final VoidCallback? onRetry;

  String get _phaseLabel {
    final value = state;
    if (value == null) return '正在准备…';
    switch (value.phase) {
      case LibraryIndexPhase.preparing:
        return '正在准备…';
      case LibraryIndexPhase.scanning:
        return value.message.isEmpty ? '正在扫描…' : value.message;
      case LibraryIndexPhase.saving:
        return '正在保存索引…';
      case LibraryIndexPhase.complete:
        return value.message.isEmpty ? '扫描完成' : value.message;
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final errorMessage = this.errorMessage;
    if (errorMessage != null) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Symbols.error, color: scheme.error, size: 20.0),
              const SizedBox(width: 8.0),
              Flexible(
                child: Text(
                  errorMessage,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: scheme.error),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12.0),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            children: [
              if (onRetry != null)
                FilledButton.tonalIcon(
                  onPressed: onRetry,
                  icon: const Icon(Symbols.refresh, size: 16),
                  label: const Text('重试'),
                ),
              const CopyIndexLogButton(),
            ],
          ),
        ],
      );
    }
    final value = state;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        LinearProgressIndicator(
          value: value?.progress,
          borderRadius: AppRadius.xsCircular,
          minHeight: 8,
        ),
        const SizedBox(height: 16.0),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Flexible(
              child: Text(
                _phaseLabel,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: scheme.onSurface, fontSize: 14),
              ),
            ),
            if (value != null && value.phase != LibraryIndexPhase.complete) ...[
              const SizedBox(width: 8.0),
              Text(
                '${(value.progress.clamp(0.0, 1.0) * 100).round()}%',
                style: TextStyle(
                  color: scheme.onSurfaceVariant,
                  fontSize: 12,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ],
        ),
        if (value != null &&
            value.phase == LibraryIndexPhase.complete &&
            value.unreadableTotal > 0) ...[
          const SizedBox(height: 8.0),
          Text(
            '${value.unreadableTotal} 个文件无法读取，已跳过；可稍后重新扫描',
            style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12),
          ),
        ],
      ],
    );
  }
}
