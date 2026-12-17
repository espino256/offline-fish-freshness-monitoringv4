@TestOn('browser')
library;

import 'dart:async';

import 'package:aqua_sense/main.dart';
import 'package:aqua_sense/screens/app_shell.dart';
import 'package:aqua_sense/screens/login_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Guest Mode navigates while Firebase remains unavailable', (
    tester,
  ) async {
    final firebase = Completer<void>();
    await tester.pumpWidget(
      AquaSenseApp(initializeFirebase: () => firebase.future),
    );
    await tester.pump();

    expect(find.byType(LoginScreen), findsOneWidget);
    expect(find.byKey(const Key('continue-as-guest')), findsOneWidget);
    expect(find.byKey(const Key('firebase-initializing')), findsOneWidget);

    await tester.ensureVisible(find.byKey(const Key('continue-as-guest')));
    await tester.tap(find.byKey(const Key('continue-as-guest')));
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 250)),
    );
    await tester.pumpAndSettle();

    final firstShell = tester.widget<AppShell>(find.byType(AppShell));
    final firstProfileId = firstShell.guestProfileId;
    expect(firstProfileId, isNotNull);
    expect(find.byType(LoginScreen), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      AquaSenseApp(initializeFirebase: () => firebase.future),
    );
    await tester.pump();
    await tester.ensureVisible(find.byKey(const Key('continue-as-guest')));
    await tester.tap(find.byKey(const Key('continue-as-guest')));
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 250)),
    );
    await tester.pumpAndSettle();

    final restartedShell = tester.widget<AppShell>(find.byType(AppShell));
    expect(restartedShell.guestProfileId, firstProfileId);
    expect(find.byType(LoginScreen), findsNothing);

    firebase.complete();
    await tester.pumpAndSettle();
    expect(find.byType(AppShell), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
