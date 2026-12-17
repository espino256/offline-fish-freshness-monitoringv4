import 'dart:convert';
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/guest_profile.dart';

class GuestProfileStore {
  static const _profilesKey = 'aqua_sense.guest_profiles.v1';
  static const _activeKey = 'aqua_sense.active_guest_profile.v1';

  Future<List<GuestProfile>> listProfiles() async {
    final preferences = await SharedPreferences.getInstance();
    final source = preferences.getString(_profilesKey);
    if (source == null || source.isEmpty) return <GuestProfile>[];
    final decoded = jsonDecode(source);
    if (decoded is! List) {
      throw const FormatException('Saved guest profiles are invalid.');
    }
    return [
      for (final item in decoded)
        if (item is Map)
          GuestProfile.fromJson(Map<String, dynamic>.from(item)),
    ];
  }

  Future<GuestProfile> getOrCreateActive() async {
    final preferences = await SharedPreferences.getInstance();
    final activeId = preferences.getString(_activeKey);
    final profiles = await listProfiles();
    for (final profile in profiles) {
      if (profile.id == activeId) return profile;
    }
    if (profiles.isNotEmpty) {
      await activate(profiles.first.id);
      return profiles.first;
    }
    return createProfile();
  }

  Future<GuestProfile> createProfile({String? name}) async {
    final profiles = await listProfiles();
    final index = profiles.length + 1;
    final profile = GuestProfile(
      id: _newId(),
      name: _cleanName(name) ?? 'Guest $index',
      createdAt: DateTime.now().toUtc(),
    );
    profiles.add(profile);
    final preferences = await SharedPreferences.getInstance();
    if (!await preferences.setString(
      _profilesKey,
      jsonEncode(profiles.map((profile) => profile.toJson()).toList()),
    )) {
      throw StateError('The guest profile could not be saved.');
    }
    await activate(profile.id);
    return profile;
  }

  Future<void> activate(String id) async {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id)) {
      throw ArgumentError.value(id, 'id', 'Invalid guest profile ID.');
    }
    final profiles = await listProfiles();
    if (!profiles.any((profile) => profile.id == id)) {
      throw StateError('Guest profile does not exist.');
    }
    final preferences = await SharedPreferences.getInstance();
    if (!await preferences.setString(_activeKey, id)) {
      throw StateError('The active guest profile could not be saved.');
    }
  }

  String? _cleanName(String? value) {
    final name = value?.trim();
    if (name == null || name.isEmpty) return null;
    if (name.length > 40 || name.contains(RegExp(r'[\r\n]'))) {
      throw ArgumentError.value(value, 'name', 'Use 1–40 characters.');
    }
    return name;
  }

  String _newId() {
    final random = Random.secure();
    return List<String>.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
}
