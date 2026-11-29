import 'dart:convert';
import 'dart:math';

import 'package:allin/data/preflop_charts.g.dart';
import 'package:allin/engine/bot_brain.dart';
import 'package:allin/engine/cards.dart';
import 'package:allin/engine/equity.dart';
import 'package:allin/engine/hand_engine.dart';
import 'package:allin/engine/notation.dart';
import 'package:allin/engine/prng.dart';
import 'package:allin/engine/types.dart';
import 'package:flutter_test/flutter_test.dart';

import 'bot_brain_ref.dart';

/* ------------------------------------------------------------------
   Reference decisions in bot_brain_ref.dart were produced by driving the
   desktop botBrain.ts under Node 23 with `Math.random = () => r` (so the
   single `rnd` draw and every "fresh" draw of a decision return the same
   constant) on scripted states: 6-max, blinds 10/20, button on seat 0
   (seats: 0 BTN, 1 SB, 2 BB, 3 UTG, 4 MP, 5 CO), a fixed deck and fixed
   hole cards. The river scenarios only ever run exact equity (no RNG), so
   the Dart port must reproduce them bit-for-bit; narrowRange on the
   flop/turn uses the seeded generator and is pinned exactly as well.
   ------------------------------------------------------------------ */

const GameConfig _cfg = GameConfig(
  seats: 6,
  startingStack: 2000,
  smallBlind: 10,
  bigBlind: 20,
);

/// Cards come off the END: burn Qc, flop Kc 8d 3h, burn Js, turn 2s,
/// burn Th, river 9c.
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

/// `Math.random = () => v`.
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

TableState _setup(
  Map<int, Archetype> archs, [
  Map<int, List<Card>> holes = const {},
]) {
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

TableState _fold(TableState s, List<int> seats) {
  for (final q in seats) {
    s = applyAction(s, q, const Action.fold());
  }
  return s;
}

/// Preflop: UTG/MP/CO fold, hero (BTN) opens 50, SB folds, BB calls; flop
/// and turn check through; optionally BB checks the river and hero bets.
TableState _toRiver(Archetype arch, List<Card> hole, [int heroBets = 0]) {
  var s = _setup({2: arch}, {2: hole});
  s = _fold(s, [3, 4, 5]);
  s = applyAction(s, 0, const Action.raise(50));
  s = applyAction(s, 1, const Action.fold());
  s = applyAction(s, 2, const Action.call(amount: 30));
  for (int i = 0; i < 2; i++) {
    s = applyAction(s, 2, const Action.check());
    s = applyAction(s, 0, const Action.check());
  }
  if (heroBets > 0) {
    s = applyAction(s, 2, const Action.check());
    s = applyAction(s, 0, Action.bet(heroBets));
  }
  return s;
}

final Map<String, dynamic> _ref =
    jsonDecode(kBotBrainRefJson) as Map<String, dynamic>;
Map<String, dynamic> _refPre(String k) =>
    (_ref['preflop'] as Map<String, dynamic>)[k] as Map<String, dynamic>;
Map<String, dynamic> _refRiver(String k) =>
    (_ref['river'] as Map<String, dynamic>)[k] as Map<String, dynamic>;
List<String> _refNarrow(String k) =>
    ((_ref['narrow'] as Map<String, dynamic>)[k] as List).cast<String>();
List<String> _refChart(String k) =>
    ((_ref['charts'] as Map<String, dynamic>)[k] as List).cast<String>();

void _expectDecision(BotDecision d, Map<String, dynamic> ref, String name) {
  final a = ref['action'] as Map<String, dynamic>;
  expect(d.action.type.label, a['type'], reason: '$name action type');
  expect(d.action.amount, a['amount'], reason: '$name action amount');
  final range = ref['range'];
  if (range == null) {
    expect(d.range, isNull, reason: '$name range');
  } else {
    expect(d.range, (range as List).cast<String>(), reason: '$name range');
  }
}

/// Decide for [seat] with `Math.random() == r`, then check against the
/// reference entry [name].
void _pinPre(TableState s, int seat, double r, String name) {
  final ref = _refPre(name);
  expect(s.street.label, ref['street']);
  expect(s.players[seat].position.label, ref['pos'], reason: '$name position');
  expect(s.pot, ref['pot'], reason: '$name pot');
  expect(s.currentBet, ref['currentBet'], reason: '$name currentBet');
  _expectDecision(decideBot(s, seat, rng: _FixedRandom(r)), ref, name);
}

void _pinRiver(TableState s, double r, String name) {
  final ref = _refRiver(name);
  expect(s.street, Street.river, reason: name);
  expect(s.board, (ref['board'] as List).cast<String>(), reason: name);
  expect(s.pot, ref['pot'], reason: '$name pot');
  expect(s.currentBet, ref['currentBet'], reason: '$name currentBet');
  _expectDecision(decideBot(s, 2, rng: _FixedRandom(r)), ref, name);
}

List<HandLabel> _bbVsBtnCall025() =>
    chartLabels(kVsRfi100['BB_vs_BTN']!['call']!, 0.25);

void main() {
  group('constants', () {
    test('DIALS and PREMIUM match the desktop', () {
      expect(kDials[Archetype.tag]!.open, 1.0);
      expect(kDials[Archetype.lag]!.threebet, 1.6);
      expect(kDials[Archetype.lag]!.limpWide, isTrue);
      expect(kDials[Archetype.nit]!.call, 0.8);
      expect(kDials[Archetype.station]!.open, 0.45);
      expect(kDials[Archetype.station]!.limpWide, isTrue);
      expect(kDials[Archetype.tag]!.limpWide, isFalse);
      expect(kPremiumList, ['AA', 'KK', 'QQ', 'AKs', 'AKo']);
      expect(kPremium, kPremiumList.toSet());
    });
  });

  group('chartLabels', () {
    test('keeps chart key order and the >= threshold (desktop reference)', () {
      expect(chartLabels(kRfi100['UTG']!, 0.4), _refChart('utg_040'));
      expect(chartLabels(kRfi100['UTG']!, 0.01), _refChart('utg_001'));
      expect(chartLabels(kRfi100['BTN']!, 0.4), _refChart('btn_040'));
      expect(
        chartLabels(kVsRfi100['BB_vs_SB']!['threebet']!, 0.25),
        _refChart('bbsb_3b_025'),
      );
      expect(
        chartLabels(kVsRfi100['BB_vs_SB']!['threebet']!, 0.5),
        _refChart('bbsb_3b_050'),
      );
      expect(
        chartLabels(kVsRfi100['MP_vs_UTG']!['call']!, 0.25),
        _refChart('mpvutg_call_025'),
      );
      // 0.5-frequency hands are included at min 0.5, excluded at 0.51.
      expect(chartLabels(kRfi100['UTG']!, 0.5), contains('A5s'));
      expect(chartLabels(kRfi100['UTG']!, 0.51), isNot(contains('A5s')));
      expect(chartLabels(const {}, 0.25), isEmpty);
    });
  });

  group('boardTexture / drawStrength', () {
    test('match the desktop for the reference boards', () {
      for (final t in (_ref['texture'] as List).cast<Map<String, dynamic>>()) {
        final board = (t['board'] as List).cast<String>();
        final tex = boardTexture(board.map(cardToInt).toList());
        expect(tex.wet, t['wet'], reason: 'wet $board');
        expect(tex.paired, t['paired'], reason: 'paired $board');
        expect(tex.highCard, t['highCard'], reason: 'highCard $board');
      }
      final draws = (_ref['draw'] as List).cast<Map<String, dynamic>>();
      expect(draws.length, greaterThan(100));
      for (final t in draws) {
        final board = (t['board'] as List).cast<String>();
        final hole = (t['hole'] as List).cast<String>();
        expect(
          drawStrength([
            cardToInt(hole[0]),
            cardToInt(hole[1]),
          ], board.map(cardToInt).toList()),
          t['draw'],
          reason: 'draw $hole on $board',
        );
      }
    });

    test('documented quirks', () {
      List<int> ints(List<String> c) => c.map(cardToInt).toList();
      // Empty board: highCard 0, and "wet" — the desktop's flushy test is
      // `max(suits) >= min(3, board.length)`, i.e. `0 >= 0` (never reached
      // in play: boardTexture only runs postflop).
      expect(boardTexture([]).wet, isTrue);
      expect(boardTexture([]).highCard, 0);
      // Ace counts low for connectivity: A23 is straighty.
      expect(boardTexture(ints(['Ah', '2d', '3c'])).wet, isTrue);
      // Monotone flop is flushy; a two-tone flop is not.
      expect(boardTexture(ints(['Qd', 'Jd', '9d'])).wet, isTrue);
      expect(boardTexture(ints(['Kc', '8d', '3h'])).wet, isFalse);
      // River: no draws at all.
      expect(
        drawStrength(ints(['As', 'Ks']), ints(['Qs', 'Js', '2s', '3d', '4h'])),
        0,
      );
      // A made straight still reads as a strong draw on the flop (as desktop).
      expect(drawStrength(ints(['Jh', 'Th']), ints(['Qd', '9c', '8s'])), 2);
      // Board-only run counts as an OESD for the holder.
      expect(
        drawStrength(ints(['As', 'Ks']), ints(['5c', '6d', '7h', '8s'])),
        2,
      );
      // Flush draw needs one of the hole cards in the suit.
      expect(drawStrength(ints(['As', '2s']), ints(['Ks', 'Qs', '3d'])), 2);
      expect(
        drawStrength(ints(['Ah', '9d']), ints(['Ks', 'Qs', '3s', '4s'])),
        0,
      );
      // ...but the ace still counts low for straights: A-2-3-4 is an OESD.
      expect(
        drawStrength(ints(['Ah', '2d']), ints(['Ks', 'Qs', '3s', '4s'])),
        2,
      );
      // Backdoor flush draw on the flop is weak (1); on the turn it is not.
      expect(drawStrength(ints(['As', '7d']), ints(['Ks', 'Qs', '3d'])), 1);
      expect(
        drawStrength(ints(['As', '7d']), ints(['Ks', 'Qs', '3d', '4h'])),
        0,
      );
      // Gutshot is weak: 4 of 5 ranks in a window without a 4-card run.
      expect(drawStrength(ints(['Ah', 'Kd']), ints(['Qc', 'Ts', '2h'])), 1);
      // A 4-card run counts as strong even when only one rank completes
      // it (AKQJ needs exactly a T) — the desktop counts runs, not outs.
      expect(drawStrength(ints(['Ah', 'Kd']), ints(['Qc', 'Js', '2h'])), 2);
    });
  });

  group('narrowRange', () {
    final stored = chartLabels(kRfi100['BTN']!, 0.4);

    test('reference stored range', () {
      expect(stored, _refNarrow('stored'));
      expect(stored.length, 97);
    });

    for (final board
        in const {
          'flop': ['Kc', '8d', '3h'],
          'turn': ['Kc', '8d', '3h', '2s'],
          'river': ['Kc', '8d', '3h', '2s', '9c'],
          'wetFlop': ['Qd', 'Jd', '9d'],
        }.entries) {
      for (final kind in NarrowKind.values) {
        test('${board.key} ${kind.name} matches the desktop exactly', () {
          for (final actual in ['KK', '72o']) {
            final key = '${board.key}_${kind.name}_$actual';
            final got = narrowRange(stored, board.value, kind, actual);
            expect(got, _refNarrow(key), reason: key);
            expect(got.length, lessThan(stored.length), reason: key);
            if (actual == 'KK') expect(got, contains('KK'));
            if (actual == '72o') expect(got, isNot(contains('72o')));
          }
        });
      }
    }

    test('small ranges pass through (same list) or gain the actual label', () {
      final small = ['AA', 'KK', 'QQ'];
      expect(
        identical(
          narrowRange(small, ['Kc', '8d', '3h'], NarrowKind.aggro, 'KK'),
          small,
        ),
        isTrue,
      );
      expect(
        narrowRange(small, ['Kc', '8d', '3h'], NarrowKind.aggro, 'KK'),
        _refNarrow('small_in'),
      );
      expect(
        narrowRange(small, ['Kc', '8d', '3h'], NarrowKind.aggro, '72o'),
        _refNarrow('small_add'),
      );
      expect(_refNarrow('small_add'), ['AA', 'KK', 'QQ', '72o']);
    });

    test('labels fully blocked by the board are dropped', () {
      final got = narrowRange(
        ['AA', 'KK', 'QQ', 'JJ', 'TT', '99', '88', '77', '66', '55'],
        ['Kc', 'Kd', 'Kh', 'Ks', '2c'],
        NarrowKind.call,
        'KK',
      );
      expect(got, _refNarrow('blocked'));
      // KK's combos are all blocked, so it is not scored — but the actual
      // label is always re-appended at the end (desktop guarantee).
      expect(got.last, 'KK');
      expect(got.length, 7);
      expect(got, ['AA', 'QQ', 'JJ', 'TT', '99', '88', 'KK']);
    });
  });

  group('decideBot preflop (desktop reference, Math.random pinned)', () {
    test('no archetype or no hole cards folds with an empty range', () {
      final s = _setup({});
      s.players[3].archetype = null;
      final d = decideBot(s, 3, rng: _FixedRandom(0));
      expect(d.action.type, ActionType.fold);
      expect(d.range, isEmpty);
      final s2 = _setup({3: Archetype.tag});
      s2.players[3].hole = null;
      expect(
        decideBot(s2, 3, rng: _FixedRandom(0)).action.type,
        ActionType.fold,
      );
    });

    test('RFI: premiums always open, 2.5bb sizing', () {
      _pinPre(_setup({3: Archetype.tag}), 3, 0.99, 'P1_tag_utg_44_099');
      _pinPre(
        _setup(
          {3: Archetype.tag},
          {
            3: ['Ac', 'Ad'],
          },
        ),
        3,
        0.99,
        'P1b_tag_utg_AA_099',
      );
    });

    test('RFI: Nit trims mixed opens (98s UTG = 0.5 * 0.35)', () {
      final s = _setup(
        {3: Archetype.nit},
        {
          3: ['9c', '8c'],
        },
      );
      _pinPre(s, 3, 0.30, 'P2_nit_utg_98s_030');
      _pinPre(s, 3, 0.10, 'P2b_nit_utg_98s_010');
    });

    test('RFI: Station limps playable hands, LAG rounds opens up', () {
      _pinPre(
        _setup(
          {3: Archetype.station},
          {
            3: ['9c', '8c'],
          },
        ),
        3,
        0.50,
        'P3_station_utg_98s_050',
      );
      final lag = _setup(
        {3: Archetype.lag},
        {
          3: ['9c', '8c'],
        },
      );
      _pinPre(lag, 3, 0.85, 'P4_lag_utg_98s_085');
      _pinPre(lag, 3, 0.95, 'P4b_lag_utg_98s_095');
    });

    test('RFI: junk never limps, even for loose types', () {
      _pinPre(
        _setup(
          {3: Archetype.nit},
          {
            3: ['7c', '2d'],
          },
        ),
        3,
        0.0,
        'P_nit_utg_72o',
      );
      _pinPre(
        _setup(
          {3: Archetype.station},
          {
            3: ['7c', '2d'],
          },
        ),
        3,
        0.0,
        'P_station_utg_72o',
      );
    });

    test('vs RFI: call / 3-bet / fold by chart frequency and archetype', () {
      var s = _setup(
        {4: Archetype.tag},
        {
          4: ['Ac', 'Qc'],
        },
      );
      s = applyAction(s, 3, const Action.raise(50));
      _pinPre(s, 4, 0.5, 'P5_tag_mp_AQs_vs_utg_050');

      var lag = _setup(
        {4: Archetype.lag},
        {
          4: ['Ac', '5c'],
        },
      );
      lag = applyAction(lag, 3, const Action.raise(50));
      _pinPre(lag, 4, 0.7, 'P5b_lag_mp_A5s_vs_utg_070');
      _pinPre(lag, 4, 0.9, 'P5c_lag_mp_A5s_vs_utg_090');

      var nit = _setup(
        {4: Archetype.nit},
        {
          4: ['Ac', '5c'],
        },
      );
      nit = applyAction(nit, 3, const Action.raise(50));
      _pinPre(nit, 4, 0.10, 'P5d_nit_mp_A5s_vs_utg_010');
    });

    test(
      'vs RFI from the BB: Station flats wide, premiums stay aggressive',
      () {
        var s = _setup(
          {2: Archetype.station},
          {
            2: ['Ac', 'Ad'],
          },
        );
        s = applyAction(s, 3, const Action.raise(50));
        s = _fold(s, [4, 5, 0, 1]);
        _pinPre(s, 2, 0.3, 'P6_station_bb_AA_vs_utg_030');
        _pinPre(s, 2, 0.9, 'P6b_station_bb_AA_vs_utg_090');

        var aq = _setup(
          {2: Archetype.station},
          {
            2: ['Ac', 'Qc'],
          },
        );
        aq = applyAction(aq, 3, const Action.raise(50));
        aq = _fold(aq, [4, 5, 0, 1]);
        _pinPre(aq, 2, 0.5, 'P6c_station_bb_AQs_vs_utg_050');

        var junk = _setup(
          {2: Archetype.tag},
          {
            2: ['7c', '2d'],
          },
        );
        junk = applyAction(junk, 3, const Action.raise(50));
        junk = _fold(junk, [4, 5, 0, 1]);
        _pinPre(junk, 2, 0.0, 'P6d_tag_bb_72o_vs_utg_000');
      },
    );

    test('vs 3-bet: AA/KK 4-bet or call, QQ class continues, junk folds', () {
      TableState threeBet(Archetype a, List<Card> hole) {
        var s = _setup({5: a}, {5: hole});
        s = applyAction(s, 3, const Action.raise(50));
        return applyAction(s, 4, const Action.raise(160));
      }

      final nitQQ = threeBet(Archetype.nit, ['Qc', 'Qd']);
      _pinPre(nitQQ, 5, 0.2, 'P7_nit_co_QQ_vs_3bet_020');
      _pinPre(nitQQ, 5, 0.5, 'P7b_nit_co_QQ_vs_3bet_050');
      final tagAA = threeBet(Archetype.tag, ['Ac', 'Ad']);
      _pinPre(tagAA, 5, 0.5, 'P7c_tag_co_AA_vs_3bet_050');
      _pinPre(tagAA, 5, 0.9, 'P7d_tag_co_AA_vs_3bet_090');
      _pinPre(
        threeBet(Archetype.station, ['7c', '2d']),
        5,
        0.0,
        'P8_station_co_72o_vs_3bet_000',
      );
      final stationA5 = threeBet(Archetype.station, ['Ac', '5c']);
      _pinPre(stationA5, 5, 0.1, 'P8b_station_co_A5s_vs_3bet_010');
      _pinPre(stationA5, 5, 0.9, 'P8c_station_co_A5s_vs_3bet_090');
    });

    // The exploit, as a test. Across 769 logged hands the bots folded 94.5%
    // of the time to a 7bb 3-bet and never adjusted: re-raises are looked up
    // as `myPosition_vs_raiserPosition`, the brain skips the charts entirely
    // once the bet is past 4.5bb, and the fallback was to fold. The pins
    // above cannot catch that — they are seven fixed hands and the leak is a
    // rate across the whole range.
    //
    // What is asserted here is deliberately NOT a magic fold rate, which
    // would just be the old chart written in a different place. It is the
    // three properties an evaluator has and a missing chart does not: most
    // hands continue when the price is good, folds go UP when the price gets
    // worse, and the archetype still means something. See
    // `tool/_threebet.dart` for the same measurement by hand.
    group('facing a 3-bet it prices rather than folds', () {
      // Hands with a claim to continue for a good price. Deliberately not
      // the set a chart would hold: a measure that encodes the exploit it is
      // meant to catch has stopped being a measure. Sixteen DISTINCT labels —
      // Ac Kd and Ac Ks are both AKo, which left no suited AK tested at all
      // and pegged the dead-zone bar below to a duplicate.
      const continues = <List<Card>>[
        ['Ac', 'Ad'], ['Kc', 'Kd'], ['Qc', 'Qd'], ['Jc', 'Jd'], //
        ['Tc', 'Td'], ['9c', '9d'], ['8c', '8d'], ['7c', '7d'],
        ['Ac', 'Kd'], ['As', 'Ks'], ['Ac', 'Qs'], ['Ac', 'Js'],
        ['Kc', 'Qs'], ['Ad', '5d'], ['Jc', 'Ts'], ['Qc', 'Js'],
      ];

      /// Seat 3 (UTG) opens 50, folds through to seat 0 (BTN) who makes it
      /// [to], blinds fold, and UTG answers for `to - 50`. The logged spot.
      TableState opened(Archetype a, List<Card> hole, int to, [int? stack]) {
        var s = _setup({3: a}, {3: hole});
        if (stack != null) s.players[3].stack = stack;
        s = applyAction(s, 3, const Action.raise(50));
        s = _fold(s, [4, 5]);
        s = applyAction(s, 0, Action.raise(to));
        return _fold(s, [1, 2]);
      }

      /// Seat 5 (CO) cold-calls into UTG's open and MP's 3-bet, owing the
      /// whole raise out of position with UTG still behind.
      TableState cold(Archetype a, List<Card> hole, int to) {
        var s = _setup({5: a}, {5: hole});
        s = applyAction(s, 3, const Action.raise(50));
        return applyAction(s, 4, Action.raise(to));
      }

      /// Fraction of (hand x RNG draw) that folds.
      double folds(
        TableState Function(Archetype, List<Card>) spot,
        Archetype arch,
        int seat,
      ) {
        var folded = 0;
        var seen = 0;
        for (final hole in continues) {
          final s = spot(arch, hole);
          for (final r in [0.05, 0.3, 0.5, 0.7, 0.95]) {
            seen++;
            final d = decideBot(s, seat, rng: _FixedRandom(r));
            if (d.action.type == ActionType.fold) folded++;
          }
        }
        return folded / seen;
      }

      test('most hands continue when the price is good', () {
        for (final arch in Archetype.values) {
          final rate = folds((a, h) => opened(a, h, 140), arch, 3);
          // 94.5% was the measured leak. AA/KK/QQ/AK — all the old policy
          // kept — is 5 of these 16 hands, so the leak scores about 69%
          // here. Half is a wide margin that still fails the old code.
          expect(rate, lessThan(0.5), reason: '$arch folded ${rate * 100}%');
        }
      });

      test('the dead zone is far smaller than the leak\'s', () {
        // The old policy continued with AA/KK/QQ/AK and nothing else — 5 of
        // these 16 hands — and folded the other 11 at every draw. Requiring
        // at least twice as many to survive ties the bar to the leak rather
        // than to whatever the current numbers happen to be.
        //
        // Deliberately NOT all 16: JTo for 90 into 220, out of position
        // against a re-raising range, is a genuine fold, and a test that
        // demanded otherwise would be asking the bots to play worse.
        const premium = {'AA', 'KK', 'QQ', 'AKs', 'AKo'};
        final premiums =
            continues
                .where((h) => premium.contains(cardsToLabel(h[0], h[1])))
                .length;
        var alive = 0;
        final dead = <String>[];
        for (final hole in continues) {
          final kept = [
            for (final r in [0.05, 0.3, 0.5, 0.7, 0.95])
              decideBot(
                opened(Archetype.tag, hole, 140),
                3,
                rng: _FixedRandom(r),
              ).action.type,
          ];
          if (kept.any((t) => t != ActionType.fold)) {
            alive++;
          } else {
            dead.add(cardsToLabel(hole[0], hole[1]));
          }
        }
        expect(
          alive,
          greaterThanOrEqualTo(2 * premiums),
          reason: '$alive/${continues.length} continue; always folded: $dead',
        );
      });

      test('a worse price folds more', () {
        for (final arch in Archetype.values) {
          final cheap = folds((a, h) => opened(a, h, 110), arch, 3);
          final dear = folds((a, h) => opened(a, h, 400), arch, 3);
          expect(cheap, lessThan(dear), reason: '$arch: $cheap vs $dear');
        }
        // And owing the whole raise, out of position, with a player still
        // behind is worse than owing the remainder of your own open.
        expect(
          folds((a, h) => opened(a, h, 140), Archetype.tag, 3),
          lessThan(folds((a, h) => cold(a, h, 140), Archetype.tag, 5)),
        );
      });

      // The equity in this branch comes from a Monte Carlo, and the branch is
      // reached from reference fixtures that pin the generator at a constant.
      // Fed from such a generator the sampler is degenerate — same index every
      // iteration — and the estimate tracks the pinned constant instead of the
      // hand. The symptom is this property breaking: with the seed removed the
      // measured rates run 29% / 41% / 34% / 50% / 50%, so a 10bb 3-bet gets
      // CALLED more often than a 7bb one. No single-price assertion catches
      // that; only the shape across prices does.
      // The equity here comes from a Monte Carlo, and this branch is reached
      // from fixtures that pin the generator at a constant. Fed from such a
      // generator the sampler is degenerate — same index every iteration — so
      // the estimate tracks the pinned constant instead of the hand.
      //
      // The property that catches it: for ONE fixed spot, `chooseByEv` walks
      // the roll down a FIXED ranking, so as the roll rises the chosen action
      // can only move away from the best one and never come back. If the
      // equity moves with the roll the ranking is rebuilt each time and the
      // sequence oscillates. Measured: 0 of 16 hands oscillate as written,
      // 11 of 16 with the seed removed, with sequences like
      // `f r c f r f r f c c r r r f r f r f r f`.
      //
      // Stated per-spot rather than across prices on purpose: each price gets
      // its own seed, so with 16 hands the fold rate per price carries about
      // 12 points of sampling noise and a cross-price comparison cannot
      // resolve anything smaller than that.
      test('for a fixed spot the action never oscillates with the roll', () {
        var oscillating = 0;
        final detail = <String>[];
        for (final hole in continues) {
          final s = opened(Archetype.tag, hole, 140);
          final seq = [
            for (var i = 0; i < 20; i++)
              decideBot(s, 3, rng: _FixedRandom(i / 20)).action.type,
          ];
          final seen = <ActionType>{};
          ActionType? prev;
          var osc = false;
          for (final a in seq) {
            if (a != prev && seen.contains(a)) osc = true;
            seen.add(a);
            prev = a;
          }
          if (osc) {
            oscillating++;
            detail.add('${hole.join()}: ${seq.map((t) => t.label[0]).join()}');
          }
        }
        expect(oscillating, 0, reason: detail.join('  '));
      });

      // Past 12bb a re-raise needs the hand, not the read: this same branch
      // answers 4-bets and 5-bets, and each priced re-raise is 2.2x the last,
      // so three compound into a pre-flop jam. Removing that gate left every
      // test in both repos green while the states were reached a thousand
      // times over, so the jam could come back silently.
      test('a 4-bet is re-raised less often than a 3-bet', () {
        /// UTG opens 50, BTN 3-bets 160, UTG 4-bets to [to]; BTN answers.
        TableState fourBet(Archetype a, List<Card> hole, int to) {
          var s = _setup({0: a}, {0: hole});
          s = applyAction(s, 3, const Action.raise(50));
          s = _fold(s, [4, 5]);
          s = applyAction(s, 0, const Action.raise(160));
          s = _fold(s, [1, 2]);
          return applyAction(s, 3, Action.raise(to));
        }

        int raises(TableState Function(Archetype, List<Card>) spot, int seat) {
          var n = 0;
          for (final hole in continues) {
            for (final r in [0.05, 0.3, 0.5, 0.7, 0.95]) {
              final d = decideBot(
                spot(Archetype.tag, hole),
                seat,
                rng: _FixedRandom(r),
              );
              if (d.action.type == ActionType.raise) n++;
            }
          }
          return n;
        }

        // 352 is past 12bb, so the deep gate is live; 160 is not.
        final deepRaises = raises((a, h) => fourBet(a, h, 352), 0);
        final shallowRaises = raises((a, h) => opened(a, h, 160), 3);
        expect(
          deepRaises,
          lessThan(shallowRaises),
          reason:
              'facing a 4-bet raised $deepRaises times, a 3-bet $shallowRaises',
        );
      });

      // When a bot cannot cover the re-raise the engine returns the raiser's
      // excess uncalled, so those chips were never winnable. Priced on the
      // whole pot the call shows positive EV and short stacks stack off. This
      // goes through decideBot deliberately: the evaluator-level test asserts
      // arithmetic the test itself performs, which cannot catch the brain
      // handing over the wrong pot.
      test('a short stack does not call off on a pot it cannot win', () {
        // Stack 400: it opens 50, leaving 350 behind against a 1000 re-raise,
        // so 600 of the 1080 on the table comes straight back to the raiser
        // and only 480 is winnable. That geometry is chosen because it makes
        // the difference decide the hand: break-even is 350/1430 = 24.5% on
        // the table pot but 350/830 = 42.2% on the real one, and junk all-in
        // against a re-raising range runs about 27%. Shallower spots do not
        // discriminate — 5bb into 16.5bb is a correct call with almost
        // anything, so the fix moves nothing there.
        TableState shortStack(Archetype a, List<Card> hole) {
          var s = _setup({3: a}, {3: hole});
          s.players[3].stack = 400;
          s = applyAction(s, 3, const Action.raise(50));
          s = _fold(s, [4, 5]);
          s = applyAction(s, 0, const Action.raise(1000));
          return _fold(s, [1, 2]);
        }

        const junk = <List<Card>>[
          ['3c', '2d'],
          ['4c', '2d'],
          ['5c', '3d'],
          ['6c', '2d'],
        ];
        for (final arch in Archetype.values) {
          for (final hole in junk) {
            final s = shortStack(arch, hole);
            final la = legalActions(s);
            expect(la.callAmount, 350, reason: 'spot drifted');
            expect(la.toCall, 950, reason: 'spot drifted');
            expect(s.pot, 1080, reason: 'spot drifted');
            for (final r in [0.05, 0.3, 0.5, 0.7, 0.95]) {
              expect(
                decideBot(s, 3, rng: _FixedRandom(r)).action.type,
                ActionType.fold,
                reason:
                    '$arch called off 350 with ${hole.join()} at roll $r, '
                    'into a pot where only 480 is winnable',
              );
            }
          }
        }
      });

      test('the archetype still means something', () {
        // One knob — stickiness — decides how much -EV a bot will wear to
        // stay in. Without it the priced branch ignored the archetype and
        // all four answered a 3-bet identically.
        expect(
          folds((a, h) => opened(a, h, 140), Archetype.nit, 3),
          greaterThan(folds((a, h) => opened(a, h, 140), Archetype.station, 3)),
        );
      });
    });

    test(
      'BB with the option: raise over limps (3bb + 1bb per limper) or check',
      () {
        TableState limped(List<Card> hole) {
          var s = _setup({2: Archetype.tag}, {2: hole});
          s = applyAction(s, 3, const Action.call(amount: 20));
          s = _fold(s, [4, 5, 0]);
          return applyAction(s, 1, const Action.call(amount: 10));
        }

        _pinPre(limped(['8c', '8d']), 2, 0.5, 'P9_tag_bb_88_option_050');
        _pinPre(limped(['7c', '2d']), 2, 0.5, 'P9b_tag_bb_72o_option_050');
        // The check range is every label minus the >= 0.5 raise-over-limps chart.
        expect(
          _refPre('P9b_tag_bb_72o_option_050')['range'],
          _refChart('setdiff_all_minus_bbsb050'),
        );
      },
    );

    test('an uncharted spot falls through to the 3-bet ladder', () {
      // MP raises over the UTG limp: UTG faces a raise from an MP aggressor,
      // and "UTG_vs_MP" is not a chart → AA still continues, 72o folds.
      var s = _setup(
        {3: Archetype.tag},
        {
          3: ['Ac', 'Ad'],
        },
      );
      s = applyAction(s, 3, const Action.call(amount: 20));
      s = applyAction(s, 4, const Action.raise(80));
      s = _fold(s, [5, 0, 1, 2]);
      expect(kVsRfi100.containsKey('UTG_vs_MP'), isFalse);
      final d = decideBot(s, 3, rng: _FixedRandom(0.5));
      expect(d.action.type, ActionType.raise);
      expect(d.action.amount, 208); // 80 * 2.6
      expect(d.range, kPremiumList);
      final call = decideBot(s, 3, rng: _FixedRandom(0.9));
      expect(call.action.type, ActionType.call);
      expect(call.action.amount, 60);
      s.players[3].hole = ['7c', '2d'];
      final junk = decideBot(s, 3, rng: _FixedRandom(0.0));
      expect(junk.action.type, ActionType.fold);
      expect(junk.range, isEmpty);
    });

    test('jittered dials override the archetype knobs', () {
      // QQ facing a 3-bet: 4-bet when rnd < 0.1 + 0.35 * aggression.
      var s = _setup(
        {5: Archetype.nit},
        {
          5: ['Qc', 'Qd'],
        },
      );
      s = applyAction(s, 3, const Action.raise(50));
      s = applyAction(s, 4, const Action.raise(160));
      // Nit aggression 0.5 → threshold 0.275: rnd 0.3 calls...
      expect(
        decideBot(s, 5, rng: _FixedRandom(0.3)).action.type,
        ActionType.call,
      );
      // ...but a jittered aggression of 0.9 → 0.415 raises.
      s.players[5].dials = const Dials(
        aggression: 0.9,
        stickiness: 0.2,
        cbetFlop: 55,
      );
      expect(
        decideBot(s, 5, rng: _FixedRandom(0.3)).action.type,
        ActionType.raise,
      );
    });
  });

  group(
    'decideBot postflop (river, exact equity, pinned from this engine)',
    () {
      test('monster not facing a bet: sized by rnd on a dry board', () {
        final s = _toRiver(Archetype.tag, ['Ks', 'Kd']);
        _pinRiver(s, 0.6, 'R1_tag_KK_nobet_060'); // 1.25 pot: 137.5 → 138
        _pinRiver(s, 0.1, 'R2_tag_KK_nobet_010'); // 0.66 pot
        _pinRiver(s, 0.3, 'R2b_tag_KK_nobet_030'); // 0.75 pot
        expect(_refRiver('R1_tag_KK_nobet_060')['action']['amount'], 138);
      });

      test('junk checks back; the stored range gains the actual label', () {
        _pinRiver(
          _toRiver(Archetype.station, ['7s', '2h']),
          0.5,
          'R3_station_72o_nobet_050',
        );
        expect(_refRiver('R3_station_72o_nobet_050')['range'], ['72o']);
      });

      test('facing a bet: value raise / call by aggression and pot odds', () {
        final s = _toRiver(Archetype.tag, ['Ks', 'Kd'], 60);
        _pinRiver(s, 0.5, 'R4_tag_KK_vs_bet60_050'); // 60 + 170 * 0.8 = 196
        _pinRiver(s, 0.9, 'R4b_tag_KK_vs_bet60_090');
      });

      test('facing a bet with junk: pot odds and the station calldown', () {
        _pinRiver(
          _toRiver(Archetype.nit, ['7s', '2h'], 60),
          0.5,
          'R5_nit_72o_vs_bet60_050',
        );
        final st = _toRiver(Archetype.station, ['7s', '2h'], 60);
        _pinRiver(st, 0.5, 'R5b_station_72o_vs_bet60_050');
        _pinRiver(st, 0.8, 'R5c_station_72o_vs_bet60_080');
        _pinRiver(
          _toRiver(Archetype.station, ['7s', '2h'], 100),
          0.5,
          'R5d_station_72o_vs_bet100_050',
        );
      });

      test(
        'scare-card barrel: LAG bluffs the K-high river at aggression * 0.12',
        () {
          // Seven-high: nothing to show down, so the only way to win is to bet.
          final s = _toRiver(Archetype.lag, ['7s', '6h']);
          _pinRiver(s, 0.05, 'R6_lag_76o_nobet_005');
          _pinRiver(s, 0.2, 'R6b_lag_76o_nobet_020');
        },
      );

      test('a hand with showdown value is not turned into a bluff', () {
        // The same seat, the same roll, the same board — but with bottom pair.
        // Against somebody who checked the flop and the turn it is ahead of
        // most of what they hold, and it used to be bet on the scare-card rung
        // regardless. Everything it beats folds and everything that calls
        // beats it, so the bet won nothing a check did not: it is a hand to
        // show down.
        final s = _toRiver(Archetype.lag, ['7s', '2h']);
        _pinRiver(s, 0.05, 'R6c_lag_72o_nobet_005');
        expect(_refRiver('R6c_lag_72o_nobet_005')['action'], {'type': 'check'});
        expect(_refRiver('R6_lag_76o_nobet_005')['action']['type'], 'bet');
      });

      test(
        'with a stored range the returned range is narrowed (exact river)',
        () {
          final stored = _bbVsBtnCall025();
          var s = _toRiver(Archetype.tag, ['Ks', 'Kd']);
          s.botRanges = {2: List.of(stored)};
          _pinRiver(s, 0.6, 'R7_tag_KK_nobet_060_stored');
          s = _toRiver(Archetype.tag, ['Ks', 'Kd'], 60);
          s.botRanges = {2: List.of(stored)};
          _pinRiver(s, 0.9, 'R7b_tag_KK_vs_bet60_090_stored');
          s = _toRiver(Archetype.station, ['7s', '2h']);
          s.botRanges = {2: List.of(stored)};
          _pinRiver(s, 0.5, 'R7c_station_72o_nobet_050_stored');
          final ref = _refRiver('R7c_station_72o_nobet_050_stored');
          expect((ref['range'] as List).length, lessThan(stored.length));
          expect(ref['range'], contains('72o'));
        },
      );

      test(
        'opponent Peek ranges cannot reveal private information to a bot',
        () {
          final s = _toRiver(Archetype.station, ['7s', '2h']);
          final before = decideBot(s.clone(), 2, rng: _FixedRandom(.6));
          for (final hidden in [
            ['54o'],
            ['88', '33'],
            ['AA'],
          ]) {
            final changed = s.clone()..botRanges = {0: hidden};
            final after = decideBot(changed, 2, rng: _FixedRandom(.6));
            expect(after.action.type, before.action.type);
            expect(after.action.amount, before.action.amount);
          }
        },
      );

      test('flop decisions consume the injected rng (deterministic)', () {
        var s = _setup(
          {2: Archetype.lag},
          {
            2: ['Ks', 'Kd'],
          },
        );
        s = _fold(s, [3, 4, 5]);
        s = applyAction(s, 0, const Action.raise(50));
        s = applyAction(s, 1, const Action.fold());
        s = applyAction(s, 2, const Action.call(amount: 30));
        expect(s.street, Street.flop);
        final a = decideBot(s, 2, rng: Random(11));
        final b = decideBot(s, 2, rng: Random(11));
        expect(a.action.type, b.action.type);
        expect(a.action.amount, b.action.amount);
        expect(a.range, b.range);
        // Top set on a dry flop: never folds, always continues with a range
        // holding its own label.
        expect(a.action.type, isNot(ActionType.fold));
        expect(a.range, contains('KK'));
      });
    },
  );

  group('performance', () {
    test('a flop decision vs a wide stored range is fast on the host', () {
      // Worst realistic case: hero's stored range is the full BB call chart,
      // so the bot samples 260 trials vs that range plus narrows its own
      // 97-label range with 80-trial seeded sims (~100 sims total).
      var s = _setup(
        {2: Archetype.lag},
        {
          2: ['Ks', 'Kd'],
        },
      );
      s = _fold(s, [3, 4, 5]);
      s = applyAction(s, 0, const Action.raise(50));
      s = applyAction(s, 1, const Action.fold());
      s = applyAction(s, 2, const Action.call(amount: 30));
      s.botRanges = {
        0: _bbVsBtnCall025(),
        2: chartLabels(kRfi100['BTN']!, 0.4),
      };
      decideBot(s, 2, rng: Random(1)); // warm-up
      final sw = Stopwatch()..start();
      for (int i = 0; i < 5; i++) {
        decideBot(s, 2, rng: Random(i));
      }
      sw.stop();
      expect(
        sw.elapsedMilliseconds,
        lessThan(400),
        reason: '5 decisions in ${sw.elapsedMilliseconds} ms',
      );
    });

    test('a multiway flop decision with NO stored ranges is fast', () {
      // The real worst case since bots started reading people: nobody has a
      // stored range, so every live opponent's range has to be inferred from
      // their session stats and then narrowed against the board — a seeded
      // sim per label, per opponent. The test above pre-seeds `botRanges`
      // and so never touches this path.
      var s = _setup({
        1: Archetype.tag,
        2: Archetype.lag,
        3: Archetype.station,
      });
      // Give everyone a session history so the reads are live rather than
      // short-circuiting on zero confidence.
      for (final p in s.players) {
        p.handsSeen = 60;
        p.vpipCount = 40;
        p.pfrCount = 22;
        p.postActionCount = 40;
        p.postAggroCount = 18;
        p.faceCbetCount = 20;
        p.foldToCbetCount = 9;
      }
      // Button is seat 0, so UTG is seat 3 and acts first. Everybody limps
      // in behind so the flop is genuinely multiway.
      s = applyAction(s, 3, const Action.call(amount: 20));
      s = _fold(s, [4, 5]);
      s = applyAction(s, 0, const Action.call(amount: 20));
      s = applyAction(s, 1, const Action.call(amount: 10));
      s = applyAction(s, 2, const Action.check());
      expect(s.street, Street.flop, reason: 'the flop should be out');
      expect(
        s.players.where((p) => !p.hasFolded).length,
        4,
        reason: 'four ways to the flop',
      );
      expect(s.botRanges, isEmpty, reason: 'nothing may be pre-seeded here');

      decideBot(s, 2, rng: Random(1)); // warm-up (and fills the range memo)
      final sw = Stopwatch()..start();
      for (int i = 0; i < 5; i++) {
        decideBot(s, 2, rng: Random(i));
      }
      sw.stop();
      expect(
        sw.elapsedMilliseconds,
        lessThan(600),
        reason: '5 multiway decisions in ${sw.elapsedMilliseconds} ms',
      );
    });
  });

  group('bot_test.ts properties (all-bot tables)', () {
    const arch = [
      Archetype.tag,
      Archetype.lag,
      Archetype.nit,
      Archetype.station,
    ];
    const junk = {
      '72o',
      '82o',
      '92o',
      'T2o',
      'J2o',
      '83o',
      '73o',
      '62o',
      '52o',
      '42o',
      '32o',
    };

    test('Run A: premiums never fold, junk never calls big, ranges narrow', () {
      final rng = Random(2024);
      var state = createTable(_cfg, rng: rng);
      for (final p in state.players) {
        p.archetype = arch[p.id % arch.length];
      }
      int premiumFolds = 0;
      int junkBigCalls = 0;
      int decisions = 0;
      int rangeExclusions = 0;
      int postflopNarrowings = 0;
      int postflopGrowths = 0;
      int checkRaises = 0;
      int hands = 0;
      final sizings = <String>{};
      // 1200 hands, not 400: a check-raise happens in well under 1% of hands
      // now that most pots are multiway (bots bluff-raise less into a field),
      // so 400 hands put the `checkRaises > 0` assertion at roughly a 1-in-20
      // chance of a spurious zero. It duly failed. Rare-event properties need
      // a sample big enough that zero means "broken", not "unlucky".
      for (int h = 0; h < 1200; h++) {
        state = startHand(state, rng: rng);
        final checkedThisStreet = <Street, Set<int>>{};
        int guard = 0;
        while (state.phase == GamePhase.betting &&
            state.toAct != null &&
            guard++ < 5000) {
          final seat = state.toAct!;
          final p = state.players[seat];
          final dec = decideBot(state, seat, rng: rng);
          if (state.street != Street.preflop) {
            final set = checkedThisStreet.putIfAbsent(
              state.street,
              () => <int>{},
            );
            if (dec.action.type == ActionType.check) set.add(seat);
            if (dec.action.type == ActionType.bet && state.pot > 0) {
              final ratio =
                  ((dec.action.amount ?? 0) / state.pot * 4).round() / 4;
              sizings.add(ratio.toStringAsFixed(2));
            }
            if (dec.action.type == ActionType.raise && set.contains(seat)) {
              checkRaises++;
            }
          }
          final hole = p.hole;
          final label = hole != null ? cardsToLabel(hole[0], hole[1]) : null;
          if (state.street == Street.preflop && label != null) {
            decisions++;
            final la = legalActions(state);
            if ((label == 'AA' || label == 'KK') &&
                dec.action.type == ActionType.fold) {
              premiumFolds++;
            }
            if (junk.contains(label) &&
                dec.action.type == ActionType.call &&
                la.callAmount >= 8 * _cfg.bigBlind) {
              junkBigCalls++;
            }
          }
          if (dec.range != null &&
              label != null &&
              dec.action.type != ActionType.fold) {
            if (!dec.range!.contains(label)) rangeExclusions++;
            if (state.street != Street.preflop) {
              final before = state.botRanges[seat]?.length ?? 0;
              if (before > 8 && dec.range!.length < before) {
                postflopNarrowings++;
              } else if (before > 8 && dec.range!.length > before) {
                postflopGrowths++;
              }
            }
          }
          if (dec.range != null) state.botRanges[seat] = dec.range!;
          state = applyAction(state, seat, dec.action);
        }
        expect(state.phase, GamePhase.handOver, reason: 'hand completes');
        hands++;
      }
      expect(hands, 1200);
      expect(
        decisions,
        greaterThan(4800),
        reason: 'saw plenty of preflop decisions',
      );
      expect(premiumFolds, 0, reason: 'AA/KK never fold preflop');
      expect(junkBigCalls, 0, reason: 'junk never calls a big raise');
      expect(
        rangeExclusions,
        0,
        reason: "stored range never excludes the bot's hand",
      );
      expect(
        postflopNarrowings,
        greaterThan(60),
        reason: 'postflop actions narrow ranges',
      );
      expect(postflopGrowths, 0, reason: 'postflop ranges never grow');
      expect(
        sizings.length,
        greaterThanOrEqualTo(3),
        reason: '3+ distinct sizings: $sizings',
      );
      expect(checkRaises, greaterThan(0), reason: 'bots check-raise');
    });

    /// Drive [hands] hands with a scripted hero (seat 0); returns hero net chips.
    int heroNet(
      int hands,
      Random rng,
      Action Function(TableState s, LegalActions la) hero,
    ) {
      var state = createTable(_cfg, rng: rng);
      for (final p in state.players) {
        if (!p.isHero) p.archetype = arch[(p.id - 1) % arch.length];
      }
      int net = 0;
      for (int h = 0; h < hands; h++) {
        state = startHand(state, rng: rng);
        int guard = 0;
        while (state.phase == GamePhase.betting &&
            state.toAct != null &&
            guard++ < 5000) {
          final seat = state.toAct!;
          if (seat == 0) {
            state = applyAction(state, 0, hero(state, legalActions(state)));
          } else {
            state = applyAction(
              state,
              seat,
              decideBot(state, seat, rng: rng).action,
            );
          }
        }
        net += state.summary?.heroNetChips ?? 0;
      }
      return net;
    }

    // The property that failed, tested where it failed.
    //
    // Self-play knows every hole card, so the equity a bot BELIEVES it has
    // can be set against the equity it really has. Facing a turn or river
    // bet the bots used to overestimate by seven to nine points — they read
    // a bettor's range as far weaker than bettors' hands are — and paid off
    // accordingly: thin turn and river calls lost 73 big blinds per 100
    // hands. Nothing in the suite noticed, because nothing compared a belief
    // with the cards.
    //
    // Measured on these seeds: +8.2 points before, -3.2 after. The bound is
    // one-sided where it matters and loose on the other side, where the
    // failure would be a table that folds everything.
    test(
      'Run D: a bot facing a turn or river bet knows roughly where it stands',
      () {
        var n = 0;
        var bias = 0.0;
        for (final seed in [11, 22, 33, 44, 55, 66]) {
          final rng = Mulberry32(seed);
          final truth = Random(seed * 7919);
          var s = createTable(_cfg, rng: rng);
          s.players[0].archetype = Archetype.tag;
          for (var h = 0; h < 200; h++) {
            for (final p in s.players) {
              p.stack = _cfg.startingStack;
            }
            s = startHand(s, rng: rng);
            var guard = 0;
            while (s.phase == GamePhase.betting &&
                s.toAct != null &&
                guard++ < 400) {
              final seat = s.toAct!;
              final street = s.street;
              final p = s.players[seat];
              final facing = legalActions(s).toCall > 0;
              final trace = BotTrace();
              final d = decideBot(s, seat, rng: rng, trace: trace);
              final t = d.action.type;
              if ((street == Street.turn || street == Street.river) &&
                  facing &&
                  trace.equity != null &&
                  (t == ActionType.fold || t == ActionType.call)) {
                final live =
                    s.players
                        .where(
                          (q) =>
                              !q.hasFolded &&
                              !q.sittingOut &&
                              q.id != seat &&
                              q.hole != null,
                        )
                        .toList();
                if (live.isNotEmpty) {
                  final real =
                      equityVsRanges(
                        comboToInts((p.hole![0], p.hole![1])),
                        s.board.map(cardToInt).toList(),
                        [
                          for (final q in live)
                            [comboToInts((q.hole![0], q.hole![1]))],
                        ],
                        iters: 300,
                        rng: truth,
                      ).equity;
                  n++;
                  bias += trace.equity! - real;
                }
              }
              s = applyAction(s, seat, d.action);
              if (d.range != null) s.botRanges[seat] = d.range!;
            }
          }
        }
        final points = 100 * bias / n;
        expect(
          n,
          greaterThan(300),
          reason: 'enough decisions to mean something',
        );
        expect(
          points,
          lessThan(3),
          reason:
              'believed ${points.toStringAsFixed(1)} points more than it had',
        );
        expect(
          points,
          greaterThan(-9),
          reason: 'believed ${(-points).toStringAsFixed(1)} points less',
        );
      },
    );

    test('a monster still bets into several players', () {
      // The calling-range test on a value bet is exact heads-up and is only
      // applied there. Against several players the honest price is a sum over
      // WHO calls, and a version that priced just "everybody folds" against
      // "everybody calls" charged a hand the equity of facing all of them
      // while paying it for one: top set against two players failed it and
      // checked.
      var s = _setup(
        {2: Archetype.tag},
        {
          2: ['Ks', 'Kd'],
        },
      );
      s = applyAction(s, 3, const Action.raise(50));
      s = applyAction(s, 4, const Action.call(amount: 50));
      s = _fold(s, [5, 0, 1]);
      s = applyAction(s, 2, const Action.call(amount: 30));
      expect(s.street, Street.flop);
      expect(s.board, ['Kc', '8d', '3h']);
      expect(s.toAct, 2);
      expect(s.players.where((p) => !p.hasFolded).length, 3);
      // Past the slowplay roll, top set bets.
      for (final r in [0.3, 0.5, 0.7, 0.9]) {
        final d = decideBot(s, 2, rng: _FixedRandom(r));
        expect(d.action.type, ActionType.bet, reason: 'roll $r');
      }
    });

    test(
      'a trace says what a decision was based on, and only after the flop',
      () {
        final pre = BotTrace();
        decideBot(
          _setup({3: Archetype.tag}),
          3,
          rng: _FixedRandom(.5),
          trace: pre,
        );
        expect(pre.equity, isNull);
        final post = BotTrace();
        decideBot(
          _toRiver(Archetype.tag, ['Ks', 'Kd']),
          2,
          rng: _FixedRandom(.5),
          trace: post,
        );
        // Top set on a dry board is well ahead of anything that checked twice.
        expect(post.equity, inInclusiveRange(.8, 1.0));
      },
    );

    // The brain sizes a bet by clamping it between the least and the most a
    // seat may put in. When the seat cannot raise at all those are the same
    // number, and the "raise" is a call.
    test('a seat that cannot raise calls, and is not recorded as raising', () {
      var s = createTable(
        const GameConfig(
          seats: 3,
          startingStack: 2000,
          smallBlind: 10,
          bigBlind: 20,
        ),
        rng: Random(1),
      );
      s = startHand(s, rng: Random(7));
      // Whoever opens the action three-handed has posted nothing. Leave them
      // exactly the big blind: calling is all they can do.
      final seat = s.toAct!;
      s.players[seat]
        ..archetype = Archetype.tag
        ..stack = 20
        ..hole = ['Ah', 'Ad'];
      expect(s.players[seat].committed, 0);
      final la = legalActions(s);
      expect(la.canRaise, isFalse);
      expect(la.canCall, isTrue);
      for (final r in [0.01, 0.3, 0.6, 0.99]) {
        final d = decideBot(s, seat, rng: _FixedRandom(r));
        // Aces want to raise. It used to come out as `raise 20` facing 20.
        expect(d.action.type, ActionType.call, reason: 'roll $r');
        expect(d.action.amount, la.callAmount, reason: 'roll $r');
        final after = applyAction(s, seat, d.action);
        expect(after.players[seat].pfrThisHand, isFalse, reason: 'not a raise');
        expect(after.aggressor, isNot(seat), reason: 'nor the aggressor');
      }
    });

    test('no decision is ever one the engine would reject', () {
      // Every shape of table, stacks down to a blind and a half, and a seat
      // making arbitrary legal moves at arbitrary sizes to put the bots in
      // spots ordinary play does not reach.
      Action chaos(LegalActions la, TableState s, Random r) {
        final options = <Action>[
          if (la.canFold) const Action.fold(),
          if (la.canCheck) const Action.check(),
          if (la.canCall) Action.call(amount: la.callAmount),
        ];
        if (la.canBet || la.canRaise) {
          final span = la.maxRaiseTo - la.minRaiseTo;
          final to = switch (r.nextInt(4)) {
            0 => la.minRaiseTo,
            1 => la.maxRaiseTo,
            2 => min(la.maxRaiseTo, max(la.minRaiseTo, s.pot)),
            _ => la.minRaiseTo + (span <= 0 ? 0 : r.nextInt(span + 1)),
          };
          final a = la.canBet ? Action.bet(to) : Action.raise(to);
          options
            ..add(a)
            ..add(a);
        }
        return options[r.nextInt(options.length)];
      }

      var decisions = 0;
      var postflop = 0;
      final illegal = <String>[];
      for (final seats in [2, 3, 6, 9]) {
        for (final stack in [30, 150, 2000]) {
          for (final ante in [0, 5]) {
            final rng = Random(seats * 1000 + stack + ante);
            var s = createTable(
              GameConfig(
                seats: seats,
                startingStack: stack,
                smallBlind: 10,
                bigBlind: 20,
                ante: ante,
              ),
              rng: rng,
            );
            for (var h = 0; h < 30; h++) {
              for (final p in s.players) {
                if (p.stack < 20) p.stack = stack; // keep the table running
              }
              s = startHand(s, rng: rng);
              var guard = 0;
              while (s.phase == GamePhase.betting &&
                  s.toAct != null &&
                  guard++ < 600) {
                final seat = s.toAct!;
                final la = legalActions(s);
                if (seat == 0) {
                  s = applyAction(s, 0, chaos(la, s, rng));
                  continue;
                }
                final trace = BotTrace();
                final d = decideBot(s, seat, rng: rng, trace: trace);
                final a = d.action;
                decisions++;
                final bad = switch (a.type) {
                  ActionType.check => !la.canCheck,
                  ActionType.call => !la.canCall || a.amount != la.callAmount,
                  ActionType.bet =>
                    !la.canBet ||
                        a.amount! < la.minRaiseTo ||
                        a.amount! > la.maxRaiseTo,
                  ActionType.raise =>
                    !la.canRaise ||
                        a.amount! < la.minRaiseTo ||
                        a.amount! > la.maxRaiseTo,
                  _ => false,
                };
                if (bad) {
                  illegal.add(
                    '$seats seats, stack $stack, ante $ante, hand $h, '
                    '${s.street.label}: ${a.type.label} ${a.amount}',
                  );
                }
                if (s.street != Street.preflop) {
                  postflop++;
                  expect(trace.equity, inInclusiveRange(0.0, 1.0));
                }
                if (d.range != null) s.botRanges[seat] = d.range!;
                s = applyAction(s, seat, a);
              }
              expect(s.phase, GamePhase.handOver, reason: 'hand $h finishes');
            }
          }
        }
      }
      expect(illegal, isEmpty, reason: illegal.take(4).join(' | '));
      expect(decisions, greaterThan(3000));
      expect(postflop, greaterThan(600));
    });

    test('Run C: stabbing every check with any two loses', () {
      final net = heroNet(600, Random(7), (s, la) {
        if (s.street == Street.preflop) {
          if (la.canCheck) return const Action.check();
          if (la.canCall && la.callAmount <= _cfg.bigBlind) {
            return Action.call(amount: la.callAmount);
          }
          return const Action.fold();
        }
        if (la.canBet) {
          return Action.bet(max(la.minRaiseTo, (s.pot * 0.66).round()));
        }
        if (la.canCheck) return const Action.check();
        return const Action.fold();
      });
      expect(
        net,
        lessThan(0),
        reason: 'stab-every-check net ${net / _cfg.bigBlind} bb',
      );
    });

    test('Run B: the open-jam maniac loses vs the field', () {
      final net = heroNet(400, Random(13), (s, la) {
        if (s.street == Street.preflop && la.canRaise) {
          return Action.raise(la.maxRaiseTo);
        }
        if (la.canCheck) return const Action.check();
        if (la.canCall) return Action.call(amount: la.callAmount);
        return const Action.fold();
      });
      expect(
        net,
        lessThan(0),
        reason: 'open-jam net ${net / _cfg.bigBlind} bb',
      );
    });
  });
}
