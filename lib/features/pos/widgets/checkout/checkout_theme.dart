// lib/features/pos/widgets/checkout/checkout_theme.dart
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

class CheckoutTheme {
  CheckoutTheme._();

  static const _prefKey = 'checkout_light_mode';

  /// Drives the Settings switch. true = light high-contrast checkout.
  static final ValueNotifier<bool> lightMode = ValueNotifier<bool>(false);

  static bool get _l => lightMode.value;

  /// Call once at startup (see main.dart below).
  static Future<void> load() async {
    try {
      final p = await SharedPreferences.getInstance();
      lightMode.value = p.getBool(_prefKey) ?? false;
    } catch (_) {}
  }

  /// Call from the Settings switch.
  static Future<void> setLight(bool value) async {
    lightMode.value = value;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setBool(_prefKey, value);
    } catch (_) {}
  }

  // Surfaces
  static Color get bg => _l ? const Color(0xFFFFFFFF) : const Color(0xFF0F1117);
  static Color get card =>
      _l ? const Color(0xFFF2F4F8) : const Color(0xFF1A1D27);
  static Color get elevated =>
      _l ? const Color(0xFFE6E9F0) : const Color(0xFF22263A);
  static Color get border =>
      _l ? const Color(0xFF374151) : const Color(0xFF5A607D);

  // Accent
  static Color get mint =>
      _l ? const Color(0xFF007A5A) : const Color(0xFF00D9A3);
  static Color get mintDim =>
      _l ? const Color(0x22007A5A) : const Color(0x2200D9A3);
  static Color get mintBorder =>
      _l ? const Color(0xFF007A5A) : const Color(0x8000D9A3);

  static Color get rose =>
      _l ? const Color(0xFFB00020) : const Color(0xFFFF6B88);
  static Color get roseDim =>
      _l ? const Color(0x22B00020) : const Color(0x22FF4D6D);
  static Color get amber =>
      _l ? const Color(0xFF8A5A00) : const Color(0xFFFFB547);
  /// Text/icon color to use ON an amber background (readable in both modes).
  static Color get onAmber => bg;
  // Text (all 7:1 or better on their background)
  static Color get textHigh =>
      _l ? const Color(0xFF000000) : const Color(0xFFFFFFFF);
  static Color get textMid =>
      _l ? const Color(0xFF1F2937) : const Color(0xFFD5D9EC);
  static Color get textLow =>
      _l ? const Color(0xFF4B5563) : const Color(0xFFA9AEC8);

  // Payment methods
  static Color get gcash =>
      _l ? const Color(0xFF0050B3) : const Color(0xFF3D9BFF);
  static Color get gcashDim =>
      _l ? const Color(0x220050B3) : const Color(0x22007DFF);
  static Color get maya =>
      _l ? const Color(0xFF006B3C) : const Color(0xFF2EE08F);
  static Color get mayaDim =>
      _l ? const Color(0x22006B3C) : const Color(0x2200C472);
  static Color get card_ =>
      _l ? const Color(0xFF8A5A00) : const Color(0xFFFFC56B);
  static Color get cardDim =>
      _l ? const Color(0x228A5A00) : const Color(0x22FFB547);
}