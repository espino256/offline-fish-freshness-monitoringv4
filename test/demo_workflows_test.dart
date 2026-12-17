import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:aqua_sense/core/app_theme.dart';
import 'package:aqua_sense/core/app_preferences.dart';
import 'package:aqua_sense/main.dart';
import 'package:aqua_sense/screens/app_shell.dart';
import 'package:aqua_sense/screens/login_screen.dart';
import 'package:aqua_sense/screens/register_screen.dart';
import 'package:aqua_sense/services/demo_session.dart';
import 'package:aqua_sense/widgets/soft_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> start(WidgetTester tester) async {
  await tester.pumpWidget(const AquaSenseApp());
  await tester.pump(const Duration(milliseconds: 2500));
  await tester.pumpAndSettle();
}

Future<void> reveal(WidgetTester tester, Finder target) async {
  if (target.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      target,
      180,
      scrollable: find.byType(Scrollable).first,
    );
  }
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
}

Future<void> tapText(WidgetTester tester, String label) async {
  final target = find.text(label).first;
  await reveal(tester, target);
  await tester.tap(target);
  await tester.pump();
  for (
    var i = 0;
    i < 100 &&
        find
            .byWidgetPredicate((w) => w is SoftButton && w.busy)
            .evaluate()
            .isNotEmpty;
    i++
  ) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
    await tester.pump(const Duration(milliseconds: 30));
  }
  await tester.pumpAndSettle();
}

Future<void> screenshot(WidgetTester tester, GlobalKey key, String name) async {
  await tester.runAsync(() async {
    final image =
        await (key.currentContext!.findRenderObject()! as RenderRepaintBoundary)
            .toImage(pixelRatio: 1);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    final folder = Directory('build/qa')..createSync(recursive: true);
    await File(
      '${folder.path}/$name.png',
    ).writeAsBytes(bytes!.buffer.asUint8List());
    image.dispose();
  });
}

// Component tests can supply synthetic sensor/image data without ever signing
// in a local user. Production AquaSenseApp has no DemoScope or bypass route.
Widget component(Widget child, DemoSession data, AppPreferences preferences) =>
    DemoScope(
      session: data,
      child: PreferencesScope(
        preferences: preferences,
        child: MaterialApp(
          theme: AppTheme.light,
          home: Scaffold(body: child),
        ),
      ),
    );
void main() {
  setUpAll(() async {
    await (FontLoader('AquaSans')
          ..addFont(rootBundle.load('assets/fonts/Roboto-Regular.ttf'))
          ..addFont(rootBundle.load('assets/fonts/Roboto-Bold.ttf')))
        .load();
    await (FontLoader(
      'MaterialIcons',
    )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
  });
  testWidgets(
    'failed Firebase initialization keeps login and guest access available',
    (tester) async {
      await tester.pumpWidget(
        AquaSenseApp(
          initializeFirebase: () async =>
              throw StateError('initialization unavailable'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('initialization unavailable'), findsOneWidget);
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(find.byKey(const Key('continue-as-guest')), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
      expect(find.text('Explore demo'), findsNothing);
      expect(find.byType(DemoScope), findsNothing);
      expect(find.byType(AppShell), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets('stalled Firebase startup does not delay login or guest entry', (
    tester,
  ) async {
    final backend = Completer<void>();
    await tester.pumpWidget(
      AquaSenseApp(initializeFirebase: () => backend.future),
    );
    await tester.pump();
    expect(find.byType(LoginScreen), findsOneWidget);
    expect(find.byKey(const Key('firebase-initializing')), findsOneWidget);
    expect(find.byKey(const Key('continue-as-guest')), findsOneWidget);
    expect(find.textContaining('did not respond in time'), findsNothing);
    expect(find.byType(AppShell), findsNothing);
    expect(find.textContaining('DEMO MODE'), findsNothing);
    await tester.pump(const Duration(seconds: 15));
    await tester.pumpAndSettle();
    expect(find.textContaining('did not respond in time'), findsOneWidget);
    expect(find.text('Retry Firebase'), findsOneWidget);
    backend.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('did not respond in time'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('Firebase retry starts another initialization attempt', (
    tester,
  ) async {
    var attempts = 0;
    await tester.pumpWidget(
      AquaSenseApp(
        initializeFirebase: () async {
          attempts++;
          if (attempts == 1) throw StateError('temporary startup failure');
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('temporary startup failure'), findsOneWidget);
    await tester.tap(find.text('Retry Firebase'));
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(find.textContaining('temporary startup failure'), findsNothing);
    expect(find.byType(LoginScreen), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets(
    'email, Google and password reset cannot simulate success without Firebase',
    (tester) async {
      await start(tester);
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Email address'),
        'person@example.com',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Password'),
        'password-123',
      );
      for (final button in ['Sign in securely', 'Forgot password?']) {
        await tapText(tester, button);
        expect(find.byType(SnackBar), findsNothing);
        expect(
          tester.widget<Text>(find.byKey(const Key('auth-message'))).data,
          contains('Unable to complete authentication'),
        );
        expect(find.byType(AppShell), findsNothing);
        expect(find.textContaining('reset link was sent'), findsNothing);
      }
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'live registration has four fields, reports missing Firebase, and keeps navigation active',
    (tester) async {
      await start(tester);
      await tapText(tester, 'Create an account');
      expect(find.byType(RegisterScreen), findsOneWidget);
      expect(find.byType(TextFormField), findsNWidgets(4));
      expect(find.text('Requested role'), findsNothing);
      for (final (label, value) in [
        ('Full name', 'New Person'),
        ('Email address', 'person@example.com'),
        ('Password', 'password-123'),
        ('Confirm password', 'password-123'),
      ]) {
        await reveal(tester, find.widgetWithText(TextFormField, label));
        await tester.enterText(
          find.widgetWithText(TextFormField, label),
          value,
        );
      }
      await tapText(tester, 'Register');
      expect(find.byType(SnackBar), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const Key('registration-error'))).data,
        contains('Unable to complete authentication'),
      );
      expect(find.byType(AppShell), findsNothing);
      await tapText(tester, 'Dismiss');
      await tapText(tester, 'Already registered? Sign in');
      expect(find.byType(LoginScreen), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
