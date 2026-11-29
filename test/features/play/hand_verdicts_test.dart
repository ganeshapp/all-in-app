/// P2's hand list carries the coach's verdict (§4.13).
///
/// `reviewLog` is emptied by every deal and `HHHand` carries no notes, so the
/// session keeps the worst verdict per finished hand. Without it the Session
/// tab's rows were "#4  +0.0 bb" and nothing else: after 60 hands there was no
/// way to find the hand you wanted to re-examine.
library;

import 'package:allin/engine/engine.dart';
import 'package:allin/features/play/providers/session_provider.dart';
import 'package:allin/services/persistence/table_options_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'harness.dart';

CoachReview _review(int id, Verdict verdict, {ReviewKind? kind}) => CoachReview(
  id: id,
  kind: kind ?? ReviewKind.decision,
  blocking: false,
  verdict: verdict,
  title: 'x',
  board: const [],
  text: 'x',
);

void main() {
  group('worstVerdict', () {
    test('ranks mistake over thin over great', () {
      expect(
        worstVerdict([
          _review(1, Verdict.great),
          _review(2, Verdict.thin),
          _review(3, Verdict.mistake),
        ]),
        Verdict.mistake,
      );
      expect(
        worstVerdict([_review(1, Verdict.great), _review(2, Verdict.thin)]),
        Verdict.thin,
      );
      expect(worstVerdict([_review(1, Verdict.great)]), Verdict.great);
    });

    test('a hand the coach never flagged gets no dot', () {
      expect(worstVerdict(const []), isNull);
      expect(
        worstVerdict([_review(1, Verdict.ok), _review(2, Verdict.info)]),
        isNull,
      );
    });

    test('bot reads are not the hero\'s verdict', () {
      expect(
        worstVerdict([_review(1, Verdict.mistake, kind: ReviewKind.bot)]),
        isNull,
      );
    });
  });

  // The fake clock never advances, so every hand here shares one `startedAt`.
  // That is the regression guard: verdicts must be keyed by hand number, or
  // hand #2 wears hand #1's mistake.
  test('a finished hand keeps its worst verdict after the next deal', () async {
    // How many verdicts first appeared when their hand was ALREADY over.
    //
    // The action is applied before the coach is asked, so when the hero's
    // action ends the hand — a call on the river, a call all-in — the hand is
    // finished while the grade is still being worked out. Those verdicts used
    // to be lost from the finished hand, and they are the ones most likely to
    // be its mistake. This counts them so the case stays exercised: which
    // seed lands on it depends on how the bots play.
    var landedLate = 0;
    for (final seed in [7, 8, 9, 10]) {
      final container = makeContainer(seed: seed, coachEnabled: true);
      addTearDown(container.dispose);
      final notifier = container.read(sessionProvider.notifier);
      SessionState read() => container.read(sessionProvider);

      // Every note seen while each hand was live, by hand number.
      final seen = <int, List<CoachReview>>{};
      final counted = <int>{};
      container.listen<SessionState>(sessionProvider, (_, next) {
        final number = next.table?.handNumber;
        if (number == null) return;
        for (final r in next.reviewLog) {
          if (!counted.add(r.id)) continue;
          (seen[number] ??= <CoachReview>[]).add(r);
          if (next.handOver &&
              r.kind == ReviewKind.decision &&
              Verdict.worst([r.verdict]) != null) {
            landedLate++;
          }
        }
      });

      notifier.newSession(const TableOptions(seats: 6));
      await settle();
      for (var hand = 0; hand < 12; hand++) {
        for (var i = 0; i < 60 && !read().handOver; i++) {
          // A blocking verdict parks the loop until P3 is acknowledged.
          if (read().activeReview?.blocking ?? false) {
            notifier.dismissReview();
            await settle();
            continue;
          }
          if (read().table?.toAct == 0) {
            final legal = read().legal;
            if (legal == null) break;
            await notifier.heroAction(
              legal.canCheck ? const Action.check() : const Action.call(),
            );
          } else {
            notifier.stepBot();
          }
          await settle();
        }
        if (!read().handOver) break;
        notifier.deal();
        await settle();
      }

      final state = read();
      expect(state.history, isNotEmpty, reason: 'seed $seed');
      expect(seen, isNotEmpty, reason: 'seed $seed: the coach said nothing');
      expect(
        state.handVerdicts,
        isNotEmpty,
        reason: 'seed $seed: no finished hand kept a verdict',
      );
      for (final hand in state.history) {
        expect(
          state.handVerdicts[hand.id],
          worstVerdict(seen[hand.id] ?? const []),
          reason: 'seed $seed, hand #${hand.id}',
        );
      }
    }
    expect(
      landedLate,
      greaterThan(0),
      reason:
          'no verdict landed after its hand was over, so the case this test '
          'exists for went unexercised — pick seeds that reach it',
    );
  });

  // Dealing before the grade comes back. The verdict belongs to the hand it
  // was for; it used to be logged onto whichever hand was on the table when
  // it arrived, and that hand then wore it when it finished.
  test(
    'a verdict that lands after the next deal stays off the new hand',
    () async {
      var raced = 0;
      for (final seed in [7, 8, 9, 10]) {
        final container = makeContainer(seed: seed, coachEnabled: true);
        addTearDown(container.dispose);
        final notifier = container.read(sessionProvider.notifier);
        SessionState read() => container.read(sessionProvider);

        notifier.newSession(const TableOptions(seats: 6));
        await settle();
        for (var hand = 0; hand < 12; hand++) {
          for (var i = 0; i < 60 && !read().handOver; i++) {
            if (read().activeReview?.blocking ?? false) {
              notifier.dismissReview();
              await settle();
              continue;
            }
            if (read().table?.toAct != 0) {
              notifier.stepBot();
              await settle();
              continue;
            }
            final legal = read().legal;
            if (legal == null) break;
            // NOT awaited: the action lands at once, the grade later.
            final graded = notifier.heroAction(
              legal.canCheck ? const Action.check() : const Action.call(),
            );
            if (!read().handOver) {
              await graded;
              await settle();
              continue;
            }
            // That action ended the hand. Deal the next one before the grade
            // for it has come back.
            final finished = read().table!.handNumber;
            notifier.deal();
            if (read().table!.handNumber == finished) {
              // No new hand: the hero went bust, which ends the session.
              await graded;
              await settle();
              break;
            }
            await graded;
            await settle();
            raced++;
            // The hero has not acted in the new hand, so nothing of the hero's
            // can be in its log yet.
            expect(
              read().reviewLog.where((r) => r.kind == ReviewKind.decision),
              isEmpty,
              reason:
                  'seed $seed: hand #$finished\'s verdict is on the next hand',
            );
          }
          if (read().sessionEnded) break;
          if (!read().handOver) continue;
          notifier.deal();
          await settle();
        }
      }
      expect(
        raced,
        greaterThan(0),
        reason: 'no hand ended on the hero\'s action',
      );
    },
  );
}
