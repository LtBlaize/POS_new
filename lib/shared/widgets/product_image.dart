// lib/shared/widgets/product_image.dart
//
// A product (or promo) photo that works offline. Order of preference:
//   1. the file saved on this device (localImagePath)
//   2. the cloud image, downloaded once and cached on disk (imageUrl)
//   3. [fallback] (for example the category icon)
//
// This widget fills the space it is given, so put it where the size is
// bounded (a SizedBox, an Expanded, or a fixed-height band).

import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/services/product_image_cache.dart';

class ProductImage extends StatefulWidget {
  const ProductImage({
    super.key,
    required this.fallback,
    this.localImagePath,
    this.imageUrl,
    this.fit = BoxFit.cover,
    this.cacheWidth,
    this.borderRadius = BorderRadius.zero,
  });

  final String? localImagePath;
  final String? imageUrl;
  final Widget fallback;
  final BoxFit fit;
  final int? cacheWidth;
  final BorderRadius borderRadius;

  @override
  State<ProductImage> createState() => _ProductImageState();
}

class _ProductImageState extends State<ProductImage> {
  // Last modified time seen per local path. A replaced photo is saved to the
  // same path, so when the time changes the old picture is evicted from
  // Flutter's in-memory image cache.
  static final Map<String, int> _seenModified = {};

  File? _file;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(ProductImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.localImagePath != widget.localImagePath ||
        oldWidget.imageUrl != widget.imageUrl) {
      _resolve();
    }
  }

  @override
  void dispose() {
    _generation++;
    super.dispose();
  }

  ({File file, bool changed})? _checkLocal() {
    final path = widget.localImagePath;
    if (path == null || path.isEmpty) return null;
    try {
      final file = File(path);
      if (!file.existsSync()) return null;
      final modified = file.lastModifiedSync().millisecondsSinceEpoch;
      final seen = _seenModified[path];
      _seenModified[path] = modified;
      return (file: file, changed: seen != null && seen != modified);
    } catch (_) {
      return null;
    }
  }

  void _resolve() {
    final generation = ++_generation;
    _file = null;

    final local = _checkLocal();
    if (local != null) {
      if (local.changed) {
        FileImage(local.file).evict().then((_) {
          if (mounted && generation == _generation) {
            setState(() => _file = local.file);
          }
        });
      } else {
        _file = local.file;
      }
      return;
    }

    final url = widget.imageUrl;
    if (url == null || url.trim().isEmpty) return;
    ProductImageCache.fileForUrl(url).then((file) {
      if (file != null && mounted && generation == _generation) {
        setState(() => _file = file);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final file = _file;
    final Widget fallback = Center(child: widget.fallback);
    final Widget child =
        file == null
            ? fallback
            : Image.file(
              file,
              fit: widget.fit,
              width: double.infinity,
              height: double.infinity,
              cacheWidth: widget.cacheWidth,
              gaplessPlayback: true,
              errorBuilder: (context, error, stackTrace) => fallback,
            );
    if (widget.borderRadius == BorderRadius.zero) return child;
    return ClipRRect(borderRadius: widget.borderRadius, child: child);
  }
}