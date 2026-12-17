import 'package:flutter/material.dart';
import '../services/firebase_service.dart';
import '../widgets/auth_layout.dart';
import '../widgets/auth_feedback.dart';
import '../widgets/auth_navigation.dart';
import '../widgets/soft_ui.dart';
import 'register_screen.dart';
export '../widgets/auth_feedback.dart' show authMessage;

class LoginScreen extends StatefulWidget {
  const LoginScreen({
    super.key,
    this.startupError,
    this.authError,
    this.firebaseInitializing = false,
    this.onRetry,
    this.onAuthenticated,
    this.onContinueAsGuest,
  });
  final String? startupError, authError;
  final bool firebaseInitializing;
  final VoidCallback? onRetry;
  final ValueChanged<String>? onAuthenticated;
  final VoidCallback? onContinueAsGuest;
  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _form = GlobalKey<FormState>();
  final _emailController = TextEditingController(),
      _passwordController = TextEditingController();
  bool _hidden = true, _busy = false;
  String? _message;

  @override
  void dispose() {
    _emailController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  void _feedback(String message) {
    setState(() => _message = message);
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
  }

  void _retryFirebase() {
    if (_busy || widget.firebaseInitializing) return;
    setState(() => _message = null);
    widget.onRetry?.call();
  }

  bool _hasEmail(String email) => email.isNotEmpty && email.contains('@');

  Future<void> _signIn() async {
    if (_busy) return;

    final email = _emailController.text.trim();
    final password = _passwordController.text.trim();

    if (!_hasEmail(email) || password.isEmpty) {
      setState(() => _message = null);
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      if (!_hasEmail(email)) {
        _feedback('Enter a valid email address.');
      } else {
        _feedback('Enter your password.');
      }
      return;
    }

    FocusScope.of(context).unfocus();
    await _runAuth(
      () => FirebaseService.signIn(email, password),
      authenticates: true,
    );
  }

  Future<void> _resetPassword() async {
    if (_busy) return;
    final email = _emailController.text.trim();
    if (!_hasEmail(email)) {
      _feedback('Enter a valid email address first.');
      return;
    }
    await _runAuth(
      () => FirebaseService.sendPasswordReset(email),
      successMessage: 'If the account exists, a password reset link was sent.',
    );
  }

  Future<void> _runAuth(
    Future<void> Function() action, {
    bool authenticates = false,
    String? successMessage,
  }) async {
    if (_busy) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await action();
      if (mounted) {
        if (successMessage != null) _feedback(successMessage);
        if (authenticates) {
          final user = FirebaseService.currentUser;
          if (user == null) {
            throw StateError(
              'Firebase did not return a signed-in user. Please retry.',
            );
          }
          openAuthenticatedDashboard(
            context,
            uid: user.uid,
            onAuthenticated: widget.onAuthenticated,
          );
        }
      }
    } catch (error) {
      if (mounted) _feedback(authMessage(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final visibleError = _message ?? widget.authError ?? widget.startupError;
    return PopScope(
      canPop: !_busy,
      child: AuthLayout(
        title: 'Welcome back',
        subtitle: 'Sign in securely with your Firebase account.',
        child: Form(
          key: _form,
          child: AutofillGroup(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (widget.firebaseInitializing) ...[
                  const SoftPanel(
                    inset: true,
                    padding: EdgeInsets.all(14),
                    child: Text(
                      'Connecting to Firebase for account access. Guest Mode is available while it connects.',
                      key: Key('firebase-initializing'),
                    ),
                  ),
                  const SizedBox(height: 20),
                ],
                if (visibleError != null) ...[
                  SoftPanel(
                    inset: true,
                    padding: const EdgeInsets.all(14),
                    child: Text(visibleError, key: const Key('auth-message')),
                  ),
                  if (widget.startupError != null && widget.onRetry != null)
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        onPressed: widget.firebaseInitializing
                            ? null
                            : _retryFirebase,
                        icon: const Icon(Icons.refresh),
                        label: const Text('Retry Firebase'),
                      ),
                    ),
                  const SizedBox(height: 20),
                ],
                SoftField(
                  child: TextFormField(
                    controller: _emailController,
                    readOnly: _busy,
                    keyboardType: TextInputType.emailAddress,
                    autofillHints: const [AutofillHints.username],
                    textInputAction: TextInputAction.next,
                    decoration: const InputDecoration(
                      labelText: 'Email address',
                      prefixIcon: Icon(Icons.alternate_email),
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                SoftField(
                  child: TextFormField(
                    controller: _passwordController,
                    readOnly: _busy,
                    obscureText: _hidden,
                    autofillHints: const [AutofillHints.password],
                    onFieldSubmitted: (_) => _signIn(),
                    decoration: InputDecoration(
                      labelText: 'Password',
                      prefixIcon: const Icon(Icons.lock_outline),
                      suffixIcon: IconButton(
                        tooltip: _hidden ? 'Show password' : 'Hide password',
                        onPressed: () => setState(() => _hidden = !_hidden),
                        icon: Icon(
                          _hidden
                              ? Icons.visibility_outlined
                              : Icons.visibility_off_outlined,
                        ),
                      ),
                    ),
                  ),
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: _resetPassword,
                    child: const Text('Forgot password?'),
                  ),
                ),
                SoftButton(
                  label: _busy ? 'Please wait…' : 'Sign in securely',
                  icon: Icons.login,
                  primary: true,
                  busy: _busy,
                  onPressed: _signIn,
                ),
                const SizedBox(height: 16),
                // Google sign-in is hidden until it is configured for the web.
                SoftButton(
                  label: 'Create an account',
                  icon: Icons.person_add_alt,
                  onPressed: () {
                    if (!_busy) {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => RegisterScreen(
                            onAuthenticated: widget.onAuthenticated,
                          ),
                        ),
                      );
                    }
                  },
                ),
                if (widget.onContinueAsGuest != null) ...[
                  const SizedBox(height: 12),
                  TextButton.icon(
                    key: const Key('continue-as-guest'),
                    onPressed: _busy ? null : widget.onContinueAsGuest,
                    icon: const Icon(Icons.offline_bolt_outlined),
                    label: const Text('Continue as a local guest'),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
