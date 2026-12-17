import 'package:aqua_sense/services/guest_profile_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('guest profiles are unique and the active profile survives restart', () async {
    final profiles = GuestProfileStore();
    final first = await profiles.getOrCreateActive();
    final second = await profiles.createProfile(name: 'Second guest');

    expect(first.id, isNot(second.id));
    await profiles.activate(second.id);

    final restarted = GuestProfileStore();
    expect((await restarted.getOrCreateActive()).id, second.id);
    expect((await restarted.listProfiles()).map((profile) => profile.id),
        containsAll([first.id, second.id]));
  });
}
