// The evaluation function. These are the properties that make it an
// evaluator rather than another table of magic numbers — the arithmetic the
// bots were missing when one of them folded for 12 chips into a pot of 534.
import 'package:allin/engine/evaluate.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('the zero point', () {
    // Folding is the zero. Chips already in the pot are not yours and must
    // not enter the comparison — that single convention is what makes the
    // real bug (a fold for 12 into 534) impossible to choose.
    test('12 into 534 is a call, and by a mile', () {
      final ranked = priceActions(
        equity: 0.25,
        pot: 534,
        callCost: 12,
        canCall: true,
      );
      expect(ranked.first.kind, PricedKind.call);
      final call = ranked.firstWhere((a) => a.kind == PricedKind.call);
      expect(call.ev, greaterThan(100));
    });

    test('even a nearly dead hand calls 12 into 534', () {
      expect(
        priceActions(
          equity: 0.04,
          pot: 534,
          callCost: 12,
          canCall: true,
        ).first.kind,
        PricedKind.call,
      );
      // And the line is where it should be, not wherever is convenient.
      expect(
        priceActions(
          equity: 0.01,
          pot: 534,
          callCost: 12,
          canCall: true,
        ).first.kind,
        PricedKind.fold,
      );
    });

    test('the price matters, not the size of the number', () {
      expect(
        priceActions(
          equity: 0.4,
          pot: 100,
          callCost: 20,
          canCall: true,
        ).first.kind,
        PricedKind.call,
      );
      expect(
        priceActions(
          equity: 0.4,
          pot: 100,
          callCost: 300,
          canCall: true,
        ).first.kind,
        PricedKind.fold,
      );
    });
  });

  group('callEv', () {
    test('at the pot odds, calling is exactly zero', () {
      // 50 to win 100 needs 50/150 = 33.3%.
      expect(callEv(1 / 3, 100, 50).abs(), lessThan(1e-9));
      expect(callEv(0.34, 100, 50), greaterThan(0));
      expect(callEv(0.32, 100, 50), lessThan(0));
    });

    test('poor realisation is worth less', () {
      expect(callEv(0.5, 100, 50, 0.5), lessThan(callEv(0.5, 100, 50)));
    });
  });

  group('raiseEv', () {
    test('a pure bluff is fold equity minus what it loses', () {
      expect(
        (raiseEv(0, 100, 50, 0.6) - (0.6 * 100 + 0.4 * -50)).abs(),
        lessThan(1e-9),
      );
    });

    // The caller matches our raise from further along than us: they already
    // have the current bet in. Counting their call as our full cost inflated
    // the called pot and made the raise outrank the call for a band of
    // equities where this function's own arithmetic says call.
    test('the caller only owes the raise minus what we owed', () {
      // Pot 240, we owe 110, we raise to 352 so our cost is 302. They put in
      // 302 - 110 = 192, so a called pot is 240 + 302 + 192 = 734, not 844.
      const pot = 240, cost = 302, toCall = 110;
      final got = raiseEv(1, pot, cost, 0, 1, toCall);
      expect(got, closeTo(pot + cost + (cost - toCall) - cost, 1e-9));
      // Over-counting is strictly generous, so the corrected figure is lower.
      expect(got, lessThan(raiseEv(1, pot, cost, 0)));
      // With nothing owed the two agree — that is the pre-existing contract.
      expect(raiseEv(0.5, pot, cost, 0.3, 1, 0), raiseEv(0.5, pot, cost, 0.3));
    });

    test('more folds, and a better hand, are each worth more', () {
      expect(
        raiseEv(0.5, 100, 50, 0.9),
        greaterThan(raiseEv(0.5, 100, 50, .1)),
      );
      expect(
        raiseEv(0.9, 100, 50, 0.2),
        greaterThan(raiseEv(0.2, 100, 50, .2)),
      );
    });
  });

  // A bet is not played against everything the other player could hold. It
  // is played against the part that calls.
  group('betEv', () {
    test(
      'a pure bluff is the folds it gets, less the bet when it does not',
      () {
        expect(
          betEv(folds: .6, equityWhenCalled: 0, pot: 100, bet: 66),
          closeTo(.6 * 100 - .4 * 66, 1e-9),
        );
      },
    );

    test('with the nuts it is the pot, plus the bet whenever they pay', () {
      expect(
        betEv(folds: .7, equityWhenCalled: 1, pot: 100, bet: 50),
        closeTo(100 + .3 * 50, 1e-9),
      );
    });

    test('ahead of the range is not a bet if what calls is ahead of you', () {
      // Bottom pair on the river against a range of mostly missed hands.
      // They fold 70% of the time, all of it hands already beaten, and the
      // 30% that call are ahead four times in five. Against the whole range
      // that is 0.7 + 0.3 * 0.2 = 76% — and "bet when equity is over 0.6"
      // bets it. Showing it down is worth 76 chips; betting it, 65.
      const pot = 100, bet = 60;
      const folds = .7, whenCalled = .2;
      const showdown = (folds + (1 - folds) * whenCalled) * pot;
      expect(
        betEv(folds: folds, equityWhenCalled: whenCalled, pot: pot, bet: bet),
        lessThan(showdown - 5),
      );
      // The same 76% made the other way round — fewer folds, but ahead of
      // the hands that call — is a value bet.
      const fewer = .4, ahead = .6;
      expect(fewer + (1 - fewer) * ahead, closeTo(.76, 1e-9));
      expect(
        betEv(folds: fewer, equityWhenCalled: ahead, pot: pot, bet: bet),
        greaterThan(showdown + 5),
      );
    });

    test('more folds are worth more to a bluff and nothing to the nuts', () {
      double bluff(double f) =>
          betEv(folds: f, equityWhenCalled: 0, pot: 100, bet: 60);
      double nuts(double f) =>
          betEv(folds: f, equityWhenCalled: 1, pot: 100, bet: 60);
      expect(bluff(.8), greaterThan(bluff(.4)));
      expect(nuts(.8), lessThan(nuts(.4)));
    });
  });

  group('betBeatsShowdown', () {
    test('it is the bet against the showdown, nothing more', () {
      // The bottom-pair bet from above: worth 65 against a showdown worth 76.
      expect(
        betBeatsShowdown(
          folds: .7,
          equityWhenCalled: .2,
          equity: .76,
          pot: 100,
          risk: 60,
          theirPrice: 60,
        ),
        isFalse,
      );
      expect(
        betBeatsShowdown(
          folds: .4,
          equityWhenCalled: .6,
          equity: .76,
          pot: 100,
          risk: 60,
          theirPrice: 60,
        ),
        isTrue,
      );
    });

    test('a bet is only as big as the other player can call', () {
      // 75 into a pot of 100 against somebody with 10 behind. They fold half
      // the time; called, the hand is 40%; against everything, 65%. Priced at
      // the 75 the bettor put out it is 62.5 against a showdown of 65 — no
      // bet. But only 10 of it can be called: 69, and a bet.
      const folds = .5, called = .4, equity = .65;
      expect(
        betBeatsShowdown(
          folds: folds,
          equityWhenCalled: called,
          equity: equity,
          pot: 100,
          risk: 75,
          theirPrice: 10,
        ),
        isTrue,
      );
      expect(
        betBeatsShowdown(
          folds: folds,
          equityWhenCalled: called,
          equity: equity,
          pot: 100,
          risk: 75,
          theirPrice: 75,
        ),
        isFalse,
        reason: 'the same bet into a stack that can call all of it',
      );
      // And never more than was bet.
      expect(
        betBeatsShowdown(
          folds: folds,
          equityWhenCalled: called,
          equity: equity,
          pot: 100,
          risk: 10,
          theirPrice: 500,
        ),
        isTrue,
      );
    });
  });

  group('realisation', () {
    test('position is worth something and a crowd realises less', () {
      expect(realisation(1, true), greaterThan(realisation(1, false)));
      expect(realisation(3, false), lessThan(realisation(1, false)));
    });

    test('deep money is worse for the caller', () {
      expect(realisation(1, false, 20), lessThan(realisation(1, false, 2)));
    });

    test('stays a fraction at any input', () {
      for (final c in [(1, true, 1.0), (5, false, 50.0), (2, true, 0.0)]) {
        final r = realisation(c.$1, c.$2, c.$3);
        expect(r, greaterThan(0), reason: '$c');
        expect(r, lessThanOrEqualTo(1), reason: '$c');
      }
    });
  });

  group('chooseByEv', () {
    final ranked = priceActions(
      equity: 0.45,
      pot: 100,
      callCost: 30,
      canCall: true,
      canRaise: true,
      raiseTo: 90,
      raiseCost: 90,
      foldsEverybody: 0.5,
    );

    test('with no band the best action is always taken', () {
      final kinds = {
        for (var i = 0; i < 50; i++) chooseByEv(ranked, i / 50, 0).kind,
      };
      expect(kinds.length, 1);
    });

    test('with a wide band it mixes', () {
      final kinds = {
        for (var i = 0; i < 50; i++) chooseByEv(ranked, i / 50, 1000).kind,
      };
      expect(kinds.length, greaterThan(1));
    });

    // Mixing must never reach past the band into a clearly worse action.
    // This is the property that broke first: a band taken as a share of the
    // pot grew with the pot, and bots called off 157bb with J2o because a
    // -900 call counted as "close enough".
    test('a 900-worse call is never mixed in on a 50-chip band', () {
      const lopsided = [
        PricedAction(PricedKind.fold, 0),
        PricedAction(PricedKind.call, -900),
      ];
      for (var i = 0; i < 50; i++) {
        expect(chooseByEv(lopsided, i / 50, 50).kind, PricedKind.fold);
      }
    });

    // When the bot cannot cover the re-raise the engine returns the raiser's
    // excess uncalled, so those chips were never winnable. The branch passes
    // the reduced pot; this pins what that reduction is worth.
    test('a pot it cannot win does not make the call positive', () {
      // Stack 100 against a 350 re-raise into a pot of 480: 250 comes back.
      const onTable = 480, toCall = 350, canPay = 100;
      final winnable = onTable - (toCall - canPay);
      final honest = priceActions(
        equity: 0.25,
        pot: winnable,
        callCost: canPay,
        canCall: true,
        realise: 0.72,
      );
      final inflated = priceActions(
        equity: 0.25,
        pot: onTable,
        callCost: canPay,
        canCall: true,
        realise: 0.72,
      );
      expect(honest.first.kind, PricedKind.fold);
      expect(inflated.first.kind, PricedKind.call);
    });

    test('no options at all is a fold', () {
      expect(chooseByEv(const [], 0.5, 10).kind, PricedKind.fold);
    });
  });
}
