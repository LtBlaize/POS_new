/// A table's display name. Plain numbers get "Table " in front ("5" -> "Table 5");
/// anything else is shown as typed ("Room 1", "Long Table 1").
String tableLabel(Object? name) {
  final s = name?.toString().trim() ?? '';
  if (s.isEmpty) return 'Table';
  return RegExp(r'^\d+$').hasMatch(s) ? 'Table $s' : s;
}
