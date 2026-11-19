// lib/core/utils/money.dart
//
// Integer-centavo money. All Samgyup amounts use this type; never convert to
// double for arithmetic. (Existing order/payment tables still use numeric
// pesos, so bridge only at the edge with Money.parse / toPesosString.)

class Money implements Comparable<Money> {
  final int centavos;
  const Money(this.centavos);

  static const Money zero = Money(0);

  factory Money.fromPesos(double pesos) => Money((pesos * 100).round());
  double toPesos() => centavos / 100;

  /// Parses "1234", "1,234.5", "1234.50", "-12.05". More than 2 decimal
  /// places is rejected rather than rounded.
  factory Money.parse(String input) {
    var t = input.trim().replaceAll(',', '');
    if (!RegExp(r'^-?\d+(\.\d{1,2})?$').hasMatch(t)) {
      throw FormatException('Invalid money amount: "$input"');
    }
    final neg = t.startsWith('-');
    if (neg) t = t.substring(1);
    final parts = t.split('.');
    final whole = int.parse(parts[0]);
    final frac = parts.length == 2 ? int.parse(parts[1].padRight(2, '0')) : 0;
    final c = whole * 100 + frac;
    return Money(neg ? -c : c);
  }

  Money operator +(Money o) => Money(centavos + o.centavos);
  Money operator -(Money o) => Money(centavos - o.centavos);
  Money times(int quantity) => Money(centavos * quantity);

  bool get isNegative => centavos < 0;
  bool get isZero => centavos == 0;

  String toPesosString() {
    final a = centavos.abs();
    final s = '${a ~/ 100}.${(a % 100).toString().padLeft(2, '0')}';
    return centavos < 0 ? '-$s' : s;
  }

  @override
  int compareTo(Money other) => centavos.compareTo(other.centavos);

  @override
  bool operator ==(Object other) => other is Money && other.centavos == centavos;

  @override
  int get hashCode => centavos.hashCode;

  @override
  String toString() => 'Money(${toPesosString()})';
}