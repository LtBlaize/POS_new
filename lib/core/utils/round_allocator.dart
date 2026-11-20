/// Next kitchen round for an order. A round is "used" if it has surviving
/// item lines, a kitchen ticket, or unsynced local lines. The first append
/// is round 2 (checkout is round 1).
int nextRound({
  int serverItemMax = 0,
  int serverTicketMax = 0,
  int localMax = 0,
}) {
  var m = 1;
  for (final v in [serverItemMax, serverTicketMax, localMax]) {
    if (v > m) m = v;
  }
  return m + 1;
}