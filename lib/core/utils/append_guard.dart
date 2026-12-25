/// Why items must not be added to an order, or null when they may be.
/// Shared by the live path and the offline replay so they cannot disagree.
String? appendRefusal({
  required bool paid,
  required bool cancelled,
  required bool billedOut,
}) {
  if (paid) return 'already paid';
  if (cancelled) return 'cancelled';
  if (billedOut) return 'sent to the cashier';
  return null;
}
