import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:mechanix_browser/features/browser/data/repositories/favicon_repository.dart';

/// The stored icon of [pageUrl], [size] logical pixels square, or [fallback]
/// while there is none. Updates when icons are fetched or deleted.
class SiteIcon extends StatefulWidget {
  final String pageUrl;
  final double size;
  final Widget fallback;

  const SiteIcon({
    super.key,
    required this.pageUrl,
    required this.size,
    required this.fallback,
  });

  @override
  State<SiteIcon> createState() => _SiteIconState();
}

class _SiteIconState extends State<SiteIcon> {
  FaviconRepository? _repository;
  Uint8List? _png;

  /// Bumped for every lookup, so a slower one can't overwrite a newer one.
  int _lookup = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final repository = context.read<FaviconRepository>();
    if (identical(repository, _repository)) return;
    _repository?.revision.removeListener(_load);
    _repository = repository..revision.addListener(_load);
    _load();
  }

  @override
  void didUpdateWidget(SiteIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pageUrl != widget.pageUrl) {
      _png = null;
      _load();
    }
  }

  @override
  void dispose() {
    _repository?.revision.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    final lookup = ++_lookup;
    final png = await _repository!.iconFor(widget.pageUrl);
    if (!mounted || lookup != _lookup || identical(png, _png)) return;
    setState(() => _png = png);
  }

  @override
  Widget build(BuildContext context) {
    final png = _png;
    return SizedBox.square(
      dimension: widget.size,
      child: png == null
          ? Center(child: widget.fallback)
          : Image.memory(
              png,
              width: widget.size,
              height: widget.size,
              fit: BoxFit.contain,
              filterQuality: FilterQuality.medium,
              gaplessPlayback: true,
              errorBuilder: (context, error, stackTrace) =>
                  Center(child: widget.fallback),
            ),
    );
  }
}
