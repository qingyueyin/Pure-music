import 'dart:async';
import 'dart:io';

import 'package:pure_music/component/index_progress_view.dart';
import 'package:pure_music/core/utils.dart';
import 'package:pure_music/services/native/library_index_service.dart';
import 'package:flutter/material.dart';

typedef IndexBuilder =
    Stream<LibraryIndexState> Function({
      required List<String> folders,
      required String indexPath,
    });

Stream<LibraryIndexState> _defaultBuildIndex({
  required List<String> folders,
  required String indexPath,
}) {
  return LibraryIndexService.instance.buildIndexFromFolders(
    folders: folders,
    indexPath: indexPath,
  );
}

class BuildIndexStateView extends StatefulWidget {
  const BuildIndexStateView({
    super.key,
    required this.indexPath,
    required this.folders,
    required this.whenIndexBuilt,
    this.buildIndex = _defaultBuildIndex,
  });

  final Directory indexPath;
  final List<String> folders;
  final FutureOr<void> Function() whenIndexBuilt;
  final IndexBuilder buildIndex;

  @override
  State<BuildIndexStateView> createState() => _BuildIndexStateViewState();
}

class _BuildIndexStateViewState extends State<BuildIndexStateView> {
  Stream<LibraryIndexState>? _buildIndexStream;
  bool _done = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _startBuild();
  }

  Stream<LibraryIndexState> _buildIndex() async* {
    try {
      final stream = widget.buildIndex(
        folders: widget.folders,
        indexPath: widget.indexPath.path,
      );
      await for (final state in stream) {
        yield state;
      }
    } catch (error, stackTrace) {
      log.library.error(
        'index.build',
        '曲库索引构建失败',
        error: error,
        stackTrace: stackTrace,
      );
      rethrow;
    }
  }

  void _startBuild() {
    final stream = _buildIndex();
    void apply() {
      _done = false;
      _errorMessage = null;
      _buildIndexStream = stream;
    }

    if (mounted && _buildIndexStream != null) {
      setState(apply);
    } else {
      apply();
    }
  }

  Future<void> _completeBuild() async {
    try {
      await widget.whenIndexBuilt();
    } catch (error, stackTrace) {
      log.app.error(
        'legacy',
        '曲库索引完成后的加载失败',
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        setState(() => _errorMessage = '曲库加载失败');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder(
      key: ObjectKey(_buildIndexStream),
      stream: _buildIndexStream,
      builder: (context, snapshot) => _buildSnapshot(snapshot),
    );
  }

  Widget _buildSnapshot(AsyncSnapshot<LibraryIndexState> snapshot) {
    if (snapshot.hasError) {
      return IndexProgressView(
        errorMessage: '曲库索引构建失败',
        onRetry: _startBuild,
      );
    }
    final errorMessage = _errorMessage;
    if (errorMessage != null) {
      return IndexProgressView(
        errorMessage: errorMessage,
        onRetry: _startBuild,
      );
    }
    if (snapshot.hasData) {
      log.app.info(
        'legacy',
        '[build index] ${snapshot.data!.progress}: ${snapshot.data!.message}',
      );
    }
    if (!_done && snapshot.connectionState == ConnectionState.done) {
      _done = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_completeBuild());
      });
    }
    // 阶段文案、不可读计数与完成态统一走共享扫描视图；
    return IndexProgressView(state: snapshot.hasData ? snapshot.data : null);
  }
}
