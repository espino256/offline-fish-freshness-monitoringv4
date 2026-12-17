import 'package:sqflite/sqflite.dart';

DatabaseFactory databaseFactoryForDesktop() =>
    throw UnsupportedError('SQLite FFI is unavailable on this platform.');
