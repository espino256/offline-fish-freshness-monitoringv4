import 'dart:async';

import 'package:aqua_sense/main.dart';
import 'package:aqua_sense/screens/dashboard_screen.dart';
import 'package:aqua_sense/screens/login_screen.dart';
import 'package:aqua_sense/screens/register_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('login renders immediately while Firebase initializes', (
    tester,
  ) async {
    final firebase = Completer<void>();
    await tester.pumpWidget(
      AquaSenseApp(initializeFirebase: () => firebase.future),
    );
    expect(find.byType(LoginScreen), findsOneWidget);
    expect(find.byKey(const Key('continue-as-guest')), findsOneWidget);
    expect(find.byType(DashboardScreen), findsNothing);
    firebase.complete();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('login validates inputs and toggles visibility', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: LoginScreen()));
    await tester.ensureVisible(find.text('Sign in securely'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sign in securely'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<Text>(find.byKey(const Key('auth-message'))).data,
      'Enter a valid email address.',
    );
    await tester.tap(find.byTooltip('Show password'));
    await tester.pump();
    expect(
      tester.widget<EditableText>(find.byType(EditableText).last).obscureText,
      isFalse,
    );
  });

  testWidgets(
    'registration has four fields without roles and validates confirmation',
    (tester) async {
      await tester.pumpWidget(const MaterialApp(home: RegisterScreen()));
      expect(find.byType(TextFormField), findsNWidgets(4));
      expect(find.byType(DropdownButtonFormField<String>), findsNothing);
      expect(find.text('Requested role'), findsNothing);
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Password'),
        'some-password',
      );
      await tester.ensureVisible(find.text('Register'));
      await tester.tap(find.text('Register'));
      await tester.pump();
      expect(find.text('Passwords do not match.'), findsOneWidget);
      expect(find.text('Enter your name.'), findsOneWidget);
    },
  );
}
