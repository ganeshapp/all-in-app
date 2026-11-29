/// Re-pins the entries of `test/engine/bot_brain_ref.dart` that belong to
/// THIS engine: the seven facing-a-3-bet ones (`P7*`, `P8*`) and every river
/// decision (`R*`).
///
///   dart run tool/regen_bot_ref.dart
///
/// The rest of that file is a desktop pin and stays one: the port is still
/// expected to match `../poker` on chart lookups and range narrowing. These
/// are the places the mobile policy deliberately leads.
///
///   - Facing a 3-bet it prices fold / call / 4-bet instead of continuing
///     only with AA/KK/QQ/AK.
///   - After the flop it reads ranges with the public opponent model, which
///     the desktop does not have, and a value bet has to be ahead of the
///     hands that call it.
///
/// Run this only for a deliberate policy change, the same rule as
/// `ALLIN_UPDATE_BOT_FIXTURE=1 flutter test test/engine/lockstep_test.dart`.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:allin/data/preflop_charts.g.dart';
import 'package:allin/engine/bot_brain.dart';
import 'package:allin/engine/hand_engine.dart';
import 'package:allin/engine/types.dart';

// Mirrors the scenario fixtures at the top of bot_brain_test.dart. Keep the
// two in step: the test asserts pot/currentBet/position before deciding, so
// a drift here fails loudly rather than silently re-pinning a different spot.
const GameConfig _cfg = GameConfig(
  seats: 6,
  startingStack: 2000,
  smallBlind: 10,
  bigBlind: 20,
);

const List<Card> _deck = [
  '2c', '3d', '4h', '5s', '6c', '7d', '8h', '9s', 'Tc', 'Jd', //
  '9c', 'Th', '2s', 'Js', '3h', '8d', 'Kc', 'Qc',
];

const Map<int, List<Card>> _holes = {
  0: ['Ah', 'Qd'],
  1: ['5c', '6d'],
  2: ['Ks', 'Kd'],
  3: ['4c', '4d'],
  4: ['Jc', 'Tc'],
  5: ['6s', '5h'],
};

class _FixedRandom implements Random {
  _FixedRandom(this.v);
  final double v;
  @override
  double nextDouble() => v;
  @override
  int nextInt(int max) => (v * max).toInt();
  @override
  bool nextBool() => v < 0.5;
}

TableState _setup(Map<int, Archetype> archs, Map<int, List<Card>> holes) {
  var s = createTable(_cfg, rng: Random(1));
  s.button = 0;
  for (final e in archs.entries) {
    s.players[e.key].archetype = e.value;
  }
  s = startHand(s, rng: Random(7));
  s.deck = List<Card>.of(_deck);
  for (final p in s.players) {
    p.hole = List<Card>.of(holes[p.id] ?? _holes[p.id]!);
  }
  return s;
}

/// UTG opens 50, MP 3-bets to 160, and seat 5 (CO) has to answer.
TableState _threeBet(Archetype a, List<Card> hole) {
  var s = _setup({5: a}, {5: hole});
  s = applyAction(s, 3, const Action.raise(50));
  return applyAction(s, 4, const Action.raise(160));
}

/// The shape `_pinPre` reads: the asserted spot, then the decision.
Map<String, dynamic> _entry(TableState s, int seat, double r) {
  final la = legalActions(s);
  final d = decideBot(s, seat, rng: _FixedRandom(r));
  return {
    'action': {
      'type': d.action.type.label,
      if (d.action.amount != null) 'amount': d.action.amount,
    },
    'range': d.range,
    'la': {
      'toCall': la.toCall,
      'canFold': la.canFold,
      'canCheck': la.canCheck,
      'canCall': la.canCall,
      'callAmount': la.callAmount,
      'canBet': la.canBet,
      'canRaise': la.canRaise,
      'minRaiseTo': la.minRaiseTo,
      'maxRaiseTo': la.maxRaiseTo,
      'potSize': s.pot,
      'bigBlind': s.bigBlind,
    },
    'pot': s.pot,
    'currentBet': s.currentBet,
    'street': s.street.label,
    'board': s.board,
    'pos': s.players[seat].position.label,
  };
}

/// BTN (seat 0, a scripted hero) opens 50 and the BB (seat 2, the bot) calls;
/// flop and turn check through; optionally the BB checks the river and the
/// hero bets [heroBets]. Mirrors `_toRiver` in bot_brain_test.dart.
TableState _toRiver(Archetype arch, List<Card> hole, [int heroBets = 0]) {
  var s = _setup({2: arch}, {2: hole});
  for (final q in [3, 4, 5]) {
    s = applyAction(s, q, const Action.fold());
  }
  s = applyAction(s, 0, const Action.raise(50));
  s = applyAction(s, 1, const Action.fold());
  s = applyAction(s, 2, const Action.call(amount: 30));
  for (var i = 0; i < 2; i++) {
    s = applyAction(s, 2, const Action.check());
    s = applyAction(s, 0, const Action.check());
  }
  if (heroBets > 0) {
    s = applyAction(s, 2, const Action.check());
    s = applyAction(s, 0, Action.bet(heroBets));
  }
  return s;
}

List<String> _bbVsBtnCall025() =>
    chartLabels(kVsRfi100['BB_vs_BTN']!['call']!, 0.25);

Map<String, Map<String, dynamic>> _river() {
  TableState stored(TableState s) =>
      s..botRanges = {2: List.of(_bbVsBtnCall025())};
  final kk = _toRiver(Archetype.tag, ['Ks', 'Kd']);
  final kkBet = _toRiver(Archetype.tag, ['Ks', 'Kd'], 60);
  final station = _toRiver(Archetype.station, ['7s', '2h'], 60);
  final lagAir = _toRiver(Archetype.lag, ['7s', '6h']);
  final lagPair = _toRiver(Archetype.lag, ['7s', '2h']);
  Map<String, dynamic> river(TableState s, double r) =>
      _entry(s, 2, r)..['rangeLen'] = null;
  final out = <String, Map<String, dynamic>>{
    'R1_tag_KK_nobet_060': river(kk, 0.6),
    'R2_tag_KK_nobet_010': river(kk, 0.1),
    'R2b_tag_KK_nobet_030': river(kk, 0.3),
    'R3_station_72o_nobet_050': river(
      _toRiver(Archetype.station, ['7s', '2h']),
      0.5,
    ),
    'R4_tag_KK_vs_bet60_050': river(kkBet, 0.5),
    'R4b_tag_KK_vs_bet60_090': river(kkBet, 0.9),
    'R5_nit_72o_vs_bet60_050': river(
      _toRiver(Archetype.nit, ['7s', '2h'], 60),
      0.5,
    ),
    'R5b_station_72o_vs_bet60_050': river(station, 0.5),
    'R5c_station_72o_vs_bet60_080': river(station, 0.8),
    'R5d_station_72o_vs_bet100_050': river(
      _toRiver(Archetype.station, ['7s', '2h'], 100),
      0.5,
    ),
    'R6_lag_76o_nobet_005': river(lagAir, 0.05),
    'R6b_lag_76o_nobet_020': river(lagAir, 0.2),
    'R6c_lag_72o_nobet_005': river(lagPair, 0.05),
    'R7_tag_KK_nobet_060_stored': river(
      stored(_toRiver(Archetype.tag, ['Ks', 'Kd'])),
      0.6,
    ),
    'R7b_tag_KK_vs_bet60_090_stored': river(
      stored(_toRiver(Archetype.tag, ['Ks', 'Kd'], 60)),
      0.9,
    ),
    'R7c_station_72o_nobet_050_stored': river(
      stored(_toRiver(Archetype.station, ['7s', '2h'])),
      0.5,
    ),
  };
  for (final e in out.values) {
    e.remove('rangeLen');
  }
  return out;
}

void main() {
  final nitQQ = _threeBet(Archetype.nit, ['Qc', 'Qd']);
  final tagAA = _threeBet(Archetype.tag, ['Ac', 'Ad']);
  final stationA5 = _threeBet(Archetype.station, ['Ac', '5c']);
  final station72 = _threeBet(Archetype.station, ['7c', '2d']);

  final fresh = <String, Map<String, dynamic>>{
    'P7_nit_co_QQ_vs_3bet_020': _entry(nitQQ, 5, 0.2),
    'P7b_nit_co_QQ_vs_3bet_050': _entry(nitQQ, 5, 0.5),
    'P7c_tag_co_AA_vs_3bet_050': _entry(tagAA, 5, 0.5),
    'P7d_tag_co_AA_vs_3bet_090': _entry(tagAA, 5, 0.9),
    'P8_station_co_72o_vs_3bet_000': _entry(station72, 5, 0.0),
    'P8b_station_co_A5s_vs_3bet_010': _entry(stationA5, 5, 0.1),
    'P8c_station_co_A5s_vs_3bet_090': _entry(stationA5, 5, 0.9),
  };

  final path = 'test/engine/bot_brain_ref.dart';
  final lines = File(path).readAsLinesSync();
  final at = lines.indexWhere((l) => l.trimLeft().startsWith('{"preflop"'));
  if (at < 0) throw StateError('could not find the JSON line in $path');

  final ref = jsonDecode(lines[at]) as Map<String, dynamic>;
  final pre = ref['preflop'] as Map<String, dynamic>;
  for (final e in fresh.entries) {
    if (!pre.containsKey(e.key)) {
      throw StateError('${e.key} is not in the reference — scenario renamed?');
    }
    // ignore: avoid_print
    print('${e.key.padRight(32)} ${jsonEncode(e.value['action'])}');
    pre[e.key] = e.value;
  }
  final riverRef = ref['river'] as Map<String, dynamic>;
  final river = _river();
  // Entries this tool owns and no longer produces are stale: drop them.
  riverRef.removeWhere((k, _) => k.startsWith('R') && !river.containsKey(k));
  for (final e in river.entries) {
    // ignore: avoid_print
    print('${e.key.padRight(34)} ${jsonEncode(e.value['action'])}');
    riverRef[e.key] = e.value;
  }
  lines[at] = jsonEncode(ref);
  File(path).writeAsStringSync('${lines.join('\n')}\n');
  // ignore: avoid_print
  print('\nre-pinned ${fresh.length + river.length} entries in $path');
}
